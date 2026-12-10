import caffeine_lang/codegen/datadog_cql
import caffeine_lang/codegen/datadog_template as templatizer
import caffeine_lang/codegen/generator_utils
import caffeine_lang/constants
import caffeine_lang/errors.{type CompilationError}
import caffeine_lang/helpers
import caffeine_lang/linker/dependency
import caffeine_lang/linker/ir.{
  type DepsValidated, type IntermediateRepresentation, type Resolved,
  IntermediateRepresentation, SloFields, ir_to_identifier,
}
import caffeine_lang/types.{
  CollectionType, Dict, PrimitiveType, String as StringType,
}
import caffeine_lang/value
import datadog_query/filter
import datadog_query/lint
import gleam/dict
import gleam/float
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/set
import gleam/string
import terra_madre/hcl
import terra_madre/terraform

/// Resolves Datadog indicator templates in an intermediate representation.
@internal
pub fn resolve_indicators(
  ir: IntermediateRepresentation(DepsValidated),
) -> Result(IntermediateRepresentation(Resolved), CompilationError) {
  let values_index = helpers.index_value_tuples(ir.values)

  use indicators_value_tuple <- result.try(
    dict.get(values_index, "indicators")
    |> result.replace_error(errors.semantic_analysis_template_resolution_error(
      msg: "expectation '"
      <> ir_to_identifier(ir)
      <> "' - missing 'indicators' field in IR",
    )),
  )

  use indicators_dict <- result.try(
    value.extract_string_dict(indicators_value_tuple.value)
    |> result.map_error(fn(_) {
      errors.semantic_analysis_template_resolution_error(
        msg: "expectation '"
        <> ir_to_identifier(ir)
        <> "' - failed to decode indicators",
      )
    }),
  )

  let identifier = ir_to_identifier(ir)

  // Resolve all indicators and collect results.
  use resolved_indicators <- result.try(
    indicators_dict
    |> dict.to_list
    |> list.try_map(fn(pair) {
      let #(key, indicator) = pair
      use resolved <- result.map(
        templatizer.parse_and_resolve_query_template_indexed(
          indicator,
          values_index,
          from: identifier,
        ),
      )
      #(key, resolved)
    }),
  )

  // Build the new indicators dict as a Value.
  let resolved_indicators_value =
    resolved_indicators
    |> list.map(fn(pair) { #(pair.0, value.StringValue(pair.1)) })
    |> dict.from_list
    |> value.DictValue

  // Create the new indicators ValueTuple.
  let new_indicators_value_tuple =
    helpers.ValueTuple(
      "indicators",
      CollectionType(Dict(PrimitiveType(StringType), PrimitiveType(StringType))),
      resolved_indicators_value,
    )

  // Also resolve templates in the "evaluation" field if present.
  let evaluation_tuple_result = dict.get(values_index, "evaluation")

  use resolved_evaluation_tuple <- result.try(case evaluation_tuple_result {
    Error(_) -> Ok(option.None)
    Ok(evaluation_tuple) -> {
      use evaluation_string <- result.try(
        value.extract_string(evaluation_tuple.value)
        |> result.map_error(fn(_) {
          errors.semantic_analysis_template_resolution_error(
            msg: "expectation '"
            <> ir_to_identifier(ir)
            <> "' - failed to decode 'evaluation' field as string",
          )
        }),
      )
      templatizer.parse_and_resolve_query_template_indexed(
        evaluation_string,
        values_index,
        from: identifier,
      )
      |> result.map(fn(resolved_evaluation) {
        option.Some(helpers.ValueTuple(
          "evaluation",
          PrimitiveType(StringType),
          value.StringValue(resolved_evaluation),
        ))
      })
    }
  })

  // Update the IR with the resolved indicators and evaluation.
  let new_values =
    ir.values
    |> list.map(fn(vt) {
      case vt.label {
        "indicators" -> new_indicators_value_tuple
        "evaluation" ->
          case resolved_evaluation_tuple {
            option.Some(new_evaluation) -> new_evaluation
            option.None -> vt
          }
        _ -> vt
      }
    })

  // Also update the structured slo fields with resolved values.
  let resolved_indicators_dict = resolved_indicators |> dict.from_list
  let resolved_eval = case resolved_evaluation_tuple {
    option.Some(vt) -> value.extract_string(vt.value) |> option.from_result
    option.None -> ir.slo.evaluation
  }
  let new_ir =
    ir.map_slo(IntermediateRepresentation(..ir, values: new_values), fn(slo) {
      SloFields(
        ..slo,
        indicators: resolved_indicators_dict,
        evaluation: resolved_eval,
      )
    })

  Ok(ir.promote(new_ir))
}

/// Default evaluation expression used when no explicit evaluation is provided.
const default_evaluation = "numerator / denominator"

/// Generate only the Terraform resources for Datadog IRs (no config/provider).
/// Returns warnings alongside the resource list.
@internal
pub fn generate_resources(
  irs: List(IntermediateRepresentation(Resolved)),
) -> Result(#(List(terraform.Resource), List(String)), CompilationError) {
  use _ <- result.try(check_resource_name_collisions(irs))
  irs
  |> list.try_fold(#([], []), fn(acc, ir) {
    let #(resources, warning_lists) = acc
    use #(resource, ir_warnings) <- result.try(ir_to_terraform_resource(ir))
    use monitors <- result.try(burn_rate_monitors(ir, resource))
    Ok(
      #(list.append(list.reverse([resource, ..monitors]), resources), [
        ir_warnings,
        ..warning_lists
      ]),
    )
  })
  |> result.map(fn(pair) {
    #(list.reverse(pair.0), list.flatten(list.reverse(pair.1)))
  })
}

/// Distinct expectations can sanitize to the same Terraform identifier
/// (e.g. `"a b"` and `"a_b"`), which Terraform would reject as a duplicate.
fn check_resource_name_collisions(
  irs: List(IntermediateRepresentation(Resolved)),
) -> Result(Nil, CompilationError) {
  irs
  |> list.try_fold(dict.new(), fn(seen, ir) {
    let resource_name =
      generator_utils.sanitize_terraform_identifier(ir.unique_identifier)
    case dict.get(seen, resource_name) {
      Ok(other) ->
        Error(generator_utils.resolution_error(
          vendor: constants.vendor_datadog,
          msg: "expectations '"
            <> other
            <> "' and '"
            <> ir_to_identifier(ir)
            <> "' both map to Terraform resource name '"
            <> resource_name
            <> "'",
        ))
      Error(Nil) -> Ok(dict.insert(seen, resource_name, ir_to_identifier(ir)))
    }
  })
  |> result.replace(Nil)
}

/// Convert a single IntermediateRepresentation to a Terraform Resource.
/// Uses CQL to parse the value expression and generate HCL blocks.
@internal
pub fn ir_to_terraform_resource(
  ir: IntermediateRepresentation(Resolved),
) -> Result(#(terraform.Resource, List(String)), CompilationError) {
  let resource_name =
    generator_utils.sanitize_terraform_identifier(ir.unique_identifier)

  let slo = ir.slo
  let threshold = slo.threshold
  let window_in_days = slo.window_in_days
  let indicators = slo.indicators
  let evaluation_expr = slo.evaluation |> option.unwrap(default_evaluation)
  let runbook = slo.runbook
  let description = slo.description

  // Parse the evaluation expression using CQL and get HCL blocks. The
  // `below_ms` override from a `Guarantees N% below <duration>` clause flows
  // through here; it overrides the time_slice latency threshold and errors on
  // a metric SLO.
  use datadog_cql.ResolvedSloHcl(slo_type, slo_blocks) <- result.try(
    datadog_cql.resolve_slo_to_hcl(evaluation_expr, indicators, slo.below_ms)
    |> result.map_error(fn(err) {
      errors.generator_slo_query_resolution_error(
        msg: "expectation '"
        <> ir_to_identifier(ir)
        <> "' - failed to resolve SLO query: "
        <> err,
      )
    }),
  )

  // Build dependency relation tags from SloFields.depends_on.
  let dependency_tags = case slo.depends_on {
    option.Some(relations) -> build_dependency_tags(relations)
    option.None -> []
  }

  // Build user-provided tags as key-value pairs.
  let user_tag_pairs = slo.tags

  // Build system tags from IR metadata.
  let system_tag_pairs =
    helpers.build_system_tag_pairs(
      org_name: ir.metadata.org_name,
      team_name: ir.metadata.team_name,
      service_name: ir.metadata.service_name,
      measurement_name: ir.metadata.measurement_name,
      friendly_label: ir.metadata.friendly_label,
      misc: ir.metadata.misc,
    )
    |> list.append(dependency_tags)

  // Detect overshadowing: user tags whose key matches a system tag key.
  let system_tag_keys =
    system_tag_pairs |> list.map(fn(pair) { pair.0 }) |> set.from_list

  let user_tag_keys =
    user_tag_pairs |> list.map(fn(pair) { pair.0 }) |> set.from_list

  let overlapping_keys = set.intersection(system_tag_keys, user_tag_keys)

  // Collect warnings about overshadowing and filter out overshadowed system tags.
  let #(final_system_tag_pairs, overshadowing_warnings) = case
    set.size(overlapping_keys) > 0
  {
    True -> {
      let warn_msgs =
        overlapping_keys
        |> set.to_list
        |> list.sort(string.compare)
        |> list.map(fn(key) {
          ir_to_identifier(ir)
          <> " - user tag '"
          <> key
          <> "' overshadows system tag"
        })
      let filtered =
        system_tag_pairs
        |> list.filter(fn(pair) { !set.contains(overlapping_keys, pair.0) })
      #(filtered, warn_msgs)
    }
    False -> #(system_tag_pairs, [])
  }

  // Warn about `@`-prefixed attributes in indicator/evaluation queries.
  // Datadog rejects these because log-based metrics expose log facet `@type`
  // as the bare metric tag `type` — querying `@type:foo` 400s.
  let at_prefixed_attrs =
    indicators
    |> dict.values
    |> list.append([evaluation_expr])
    |> list.flat_map(lint.at_prefixed_attrs)
    |> list.unique
  let at_prefix_warnings =
    at_prefixed_attrs
    |> list.sort(string.compare)
    |> list.map(fn(attr) {
      ir_to_identifier(ir)
      <> " - query references '"
      <> attr
      <> "' which Datadog rejects in metric SLO filters; use bare '"
      <> string.drop_start(attr, 1)
      <> "' instead (Datadog strips '@' from log-based metric attribute names)"
    })

  let warnings = list.append(overshadowing_warnings, at_prefix_warnings)

  let tags =
    list.append(final_system_tag_pairs, user_tag_pairs)
    |> list.map(fn(pair) { hcl.StringLiteral(filter.tag(pair.0, pair.1)) })
    |> hcl.ListExpr

  let identifier = ir_to_identifier(ir)

  use window_in_days_string <- result.try(
    window_to_timeframe(window_in_days)
    |> result.map_error(fn(err) { errors.prefix_error(err, identifier) }),
  )

  // Build the thresholds block (common to both types).
  let thresholds_block =
    hcl.simple_block("thresholds", [
      #("timeframe", hcl.StringLiteral(window_in_days_string)),
      #("target", hcl.FloatLiteral(threshold)),
    ])

  let type_str = case slo_type {
    datadog_cql.TimeSliceSlo -> "time_slice"
    datadog_cql.MetricSlo -> "metric"
  }

  let base_attributes = [
    #("name", hcl.StringLiteral(ir.metadata.friendly_label.value)),
    #("type", hcl.StringLiteral(type_str)),
    #("tags", tags),
  ]

  let attributes = case build_description_expr(description, runbook) {
    option.Some(desc_expr) -> [#("description", desc_expr), ..base_attributes]
    option.None -> base_attributes
  }

  Ok(#(
    terraform.Resource(
      type_: "datadog_service_level_objective",
      name: resource_name,
      attributes: dict.from_list(attributes),
      blocks: list.append(slo_blocks, [thresholds_block]),
      meta: hcl.empty_meta(),
      lifecycle: option.None,
    ),
    warnings,
  ))
}

/// Combine the SLO description (from `###` doc comments) with the runbook
/// link, if either is present. Multi-line descriptions render as an HCL
/// heredoc; single-line descriptions render as a plain string literal.
fn build_description_expr(
  description: option.Option(String),
  runbook: option.Option(String),
) -> option.Option(hcl.Expr) {
  description_text(description, runbook)
  |> option.map(description_text_to_expr)
}

fn description_text(
  description: option.Option(String),
  runbook: option.Option(String),
) -> option.Option(String) {
  let runbook_link = option.map(runbook, fn(url) { "[Runbook](" <> url <> ")" })
  case description, runbook_link {
    option.None, option.None -> option.None
    option.Some(d), option.None -> option.Some(d)
    option.None, option.Some(r) -> option.Some(r)
    option.Some(d), option.Some(r) -> option.Some(d <> "\n\n" <> r)
  }
}

/// A multiwindow burn rate alert: fires when the burn rate exceeds `rate`
/// over both `long_window` and `short_window`.
type BurnRateAlert {
  BurnRateAlert(
    severity: String,
    rate: Float,
    long_window: String,
    short_window: String,
  )
}

/// Datadog's recommended fast/slow burn rate alerts per SLO timeframe.
/// See https://docs.datadoghq.com/service_level_objectives/burn_rate/
fn burn_rate_alerts(window_in_days: Int) -> List(BurnRateAlert) {
  let #(fast, slow) = case window_in_days {
    7 -> #(16.8, 5.6)
    90 -> #(21.6, 10.8)
    _ -> #(14.4, 6.0)
  }
  [
    BurnRateAlert("fast", fast, "1h", "5m"),
    BurnRateAlert("slow", slow, "6h", "30m"),
  ]
}

/// Builds the `slo alert` monitors for an IR with an `Escalates to` clause.
/// Monitors copy the SLO resource's tags so they stay in sync.
fn burn_rate_monitors(
  ir: IntermediateRepresentation(Resolved),
  slo_resource: terraform.Resource,
) -> Result(List(terraform.Resource), CompilationError) {
  case ir.slo.escalates_to {
    [] -> Ok([])
    targets -> {
      let alerts = burn_rate_alerts(ir.slo.window_in_days)
      use _ <- result.try(check_burn_rates_allowed(ir, alerts))
      use timeframe <- result.map(window_to_timeframe(ir.slo.window_in_days))
      let tags =
        dict.get(slo_resource.attributes, "tags")
        |> result.unwrap(hcl.ListExpr([]))
      list.map(alerts, fn(alert) {
        burn_rate_monitor(
          ir,
          slo_resource.name,
          timeframe,
          tags,
          targets,
          alert,
        )
      })
    }
  }
}

/// Datadog rejects burn rates above `1 / (1 - target)`, so low targets can't
/// use the recommended fast burn rate.
fn check_burn_rates_allowed(
  ir: IntermediateRepresentation(Resolved),
  alerts: List(BurnRateAlert),
) -> Result(Nil, CompilationError) {
  let error_budget = 1.0 -. ir.slo.threshold /. 100.0
  list.try_each(alerts, fn(alert) {
    case alert.rate *. error_budget <=. 1.0 {
      True -> Ok(Nil)
      False -> {
        let min_target = { 1.0 -. 1.0 /. alert.rate } *. 100.0
        Error(generator_utils.resolution_error(
          vendor: constants.vendor_datadog,
          msg: "expectation '"
            <> ir_to_identifier(ir)
            <> "' - 'Escalates to' requires a target of at least "
            <> float.to_string(float.to_precision(min_target, 2))
            <> "% for a "
            <> int.to_string(ir.slo.window_in_days)
            <> "d window (Datadog caps burn rate alerts at 1 / (1 - target))",
        ))
      }
    }
  })
}

fn burn_rate_monitor(
  ir: IntermediateRepresentation(Resolved),
  slo_resource_name: String,
  timeframe: String,
  tags: hcl.Expr,
  targets: List(String),
  alert: BurnRateAlert,
) -> terraform.Resource {
  let label = ir.metadata.friendly_label.value
  let rate = case float.floor(alert.rate) == alert.rate {
    True -> int.to_string(float.truncate(alert.rate))
    False -> float.to_string(alert.rate)
  }
  let slo_id =
    hcl.GetAttr(
      hcl.GetAttr(
        hcl.Identifier("datadog_service_level_objective"),
        slo_resource_name,
      ),
      "id",
    )
  let query =
    hcl.TemplateExpr([
      hcl.LiteralPart("burn_rate(\""),
      hcl.Interpolation(slo_id),
      hcl.LiteralPart(
        "\").over(\""
        <> timeframe
        <> "\").long_window(\""
        <> alert.long_window
        <> "\").short_window(\""
        <> alert.short_window
        <> "\") > "
        <> rate,
      ),
    ])
  let headline =
    label
    <> " is burning its error budget at "
    <> rate
    <> "x the sustainable rate over the last "
    <> alert.long_window
    <> "."
  let message =
    [
      option.Some(headline),
      description_text(ir.slo.description, ir.slo.runbook),
      option.Some(string.join(targets, " ")),
    ]
    |> option.values
    |> string.join("\n\n")

  terraform.Resource(
    type_: "datadog_monitor",
    name: slo_resource_name <> "_" <> alert.severity <> "_burn",
    attributes: dict.from_list([
      #("name", hcl.StringLiteral(label <> " " <> alert.severity <> " burn")),
      #("type", hcl.StringLiteral("slo alert")),
      #("query", query),
      #("message", description_text_to_expr(message)),
      #("tags", tags),
    ]),
    blocks: [
      hcl.simple_block("monitor_thresholds", [
        #("critical", hcl.FloatLiteral(alert.rate)),
      ]),
    ],
    meta: hcl.empty_meta(),
    lifecycle: option.None,
  )
}

fn description_text_to_expr(text: String) -> hcl.Expr {
  case string.contains(text, "\n") {
    True -> hcl.Heredoc("EOT", True, [hcl.LiteralPart(text <> "\n")])
    False -> hcl.StringLiteral(text)
  }
}

/// Build dependency relation tag pairs from the relations dict.
/// Generates pairs like #("soft_dependency", "target1,target2").
fn build_dependency_tags(
  relations: dict.Dict(dependency.DependencyRelationType, List(String)),
) -> List(#(String, String)) {
  relations
  |> dict.to_list
  |> list.sort(fn(a, b) {
    string.compare(
      dependency.relation_type_to_string(a.0),
      dependency.relation_type_to_string(b.0),
    )
  })
  |> list.map(fn(pair) {
    let #(relation_type, targets) = pair
    let sorted_targets = targets |> list.sort(string.compare)
    #(
      dependency.relation_type_to_string(relation_type) <> "_dependency",
      string.join(sorted_targets, ","),
    )
  })
}

/// Convert window_in_days to Datadog timeframe string.
/// Range (1-90) is guaranteed by the standard library; Datadog further restricts to {7, 30, 90}.
@internal
pub fn window_to_timeframe(days: Int) -> Result(String, CompilationError) {
  let days_string = int.to_string(days)
  case days {
    7 | 30 | 90 -> Ok(days_string <> "d")
    _ ->
      Error(generator_utils.resolution_error(
        vendor: constants.vendor_datadog,
        msg: "Illegal window_in_days value: "
          <> days_string
          <> ". Accepted values are 7, 30, or 90.",
      ))
  }
}
