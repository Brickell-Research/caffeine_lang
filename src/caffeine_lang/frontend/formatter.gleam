/// AST-based pretty-printer for Caffeine source files.
/// Parses source to AST then emits canonical formatting.
import caffeine_lang/frontend/ast.{
  type Comment, type ExpectItem, type ExpectsFile, type Extendable, type Field,
  type Literal, type MeasurementItem, type MeasurementsFile, type Parsed,
  type Struct, type TypeAlias, ExtendableProvides, ExtendableRequires,
  LiteralDuration, LiteralFalse, LiteralFloat, LiteralInteger, LiteralList,
  LiteralPercentage, LiteralString, LiteralStruct, LiteralTrue, LiteralValue,
  Struct, TypeValue,
}
import caffeine_lang/frontend/parser
import caffeine_lang/frontend/token
import caffeine_lang/frontend/tokenizer
import caffeine_lang/types.{
  type CollectionTypes, type ModifierTypes, type ParsedType, type PrimitiveTypes,
  type RefinementTypes, Boolean, Defaulted, Dict, Float, InclusiveRange, Integer,
  List as ListType, NumericType, OneOf, Optional, ParsedCollection,
  ParsedModifier, ParsedPrimitive, ParsedRecord, ParsedRefinement,
  ParsedTypeAliasRef, Percentage, SemanticType, String as StringType, URL,
}
import gleam/bool
import gleam/dict
import gleam/float
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/set
import gleam/string

type FieldContext {
  TypeFields
  LiteralFields
}

/// Format a Caffeine source file. Auto-detects whether it's a measurements or expectations file.
/// Expectations files are detected by the presence of the `Guarantees` keyword;
/// all other files are treated as measurements files.
pub fn format(source: String) -> Result(String, String) {
  use tokens <- result.try(
    tokenizer.tokenize(source)
    |> result.map_error(fn(_) { "Tokenization error" }),
  )

  let has_expectations =
    list.any(tokens, fn(ptok) {
      case ptok {
        token.PositionedToken(token.KeywordGuarantees, _, _) -> True
        _ -> False
      }
    })

  case has_expectations {
    True -> {
      use parsed <- result.try(
        parser.parse_expects_tokens(tokens)
        |> result.map_error(fn(err) { "Parse error: " <> string.inspect(err) }),
      )
      Ok(format_expects_file(parsed))
    }
    False -> {
      use parsed <- result.try(
        parser.parse_measurements_tokens(tokens)
        |> result.map_error(fn(err) { "Parse error: " <> string.inspect(err) }),
      )
      Ok(format_measurements_file(parsed))
    }
  }
}

fn format_measurements_file(file: MeasurementsFile(Parsed)) -> String {
  let sections: List(String) = []

  let sections = case file.type_aliases {
    [] -> sections
    aliases ->
      list.append(sections, [
        list.map(aliases, format_type_alias) |> string.join("\n"),
      ])
  }

  let sections = case file.extendables {
    [] -> sections
    extendables ->
      list.append(sections, [
        list.map(extendables, format_extendable) |> string.join("\n"),
      ])
  }

  let sections = case file.items {
    [] -> sections
    items ->
      list.append(sections, [
        list.map(items, format_measurement_item) |> string.join("\n\n"),
      ])
  }

  let trailing = format_comments(file.trailing_comments, "")

  string.join(sections, "\n\n") <> "\n" <> trailing
}

fn format_expects_file(file: ExpectsFile(Parsed)) -> String {
  let sections: List(String) = []

  let sections = case file.extendables {
    [] -> sections
    extendables ->
      list.append(sections, [
        list.map(extendables, format_extendable) |> string.join("\n"),
      ])
  }

  let sections = case file.items {
    [] -> sections
    items -> list.append(sections, list.map(items, format_expect_item))
  }

  let trailing = format_comments(file.trailing_comments, "")

  string.join(sections, "\n\n") <> "\n" <> trailing
}

fn format_comments(comments: List(Comment), indent: String) -> String {
  case comments {
    [] -> ""
    _ ->
      comments
      |> list.map(fn(c) {
        case c {
          ast.LineComment(text) -> indent <> "#" <> text <> "\n"
          ast.SectionComment(text) -> indent <> "##" <> text <> "\n"
          ast.DocComment(text) -> indent <> "###" <> text <> "\n"
        }
      })
      |> string.concat
  }
}

fn format_type_alias(alias: TypeAlias) -> String {
  format_comments(alias.leading_comments, "")
  <> alias.name
  <> " (Type): "
  <> format_type(alias.type_)
}

fn format_extendable(ext: Extendable) -> String {
  let kind_str = case ext.kind {
    ExtendableRequires -> "Requires"
    ExtendableProvides -> "Provides"
  }
  let context = case ext.kind {
    ExtendableRequires -> TypeFields
    ExtendableProvides -> LiteralFields
  }
  format_comments(ext.leading_comments, "")
  <> ext.name
  <> " ("
  <> kind_str
  <> "): "
  <> format_struct(ext.body, 0, context)
}

fn format_measurement_item(item: MeasurementItem) -> String {
  let comments = format_comments(item.leading_comments, "")
  let name_line =
    "\""
    <> item.name
    <> "\""
    <> format_expectation_type(item.expectation_type)
    <> format_extends(item.extends)
    <> ":"

  let requires =
    format_comments(item.requires_comments, "  ")
    <> "  Requires "
    <> format_struct(item.requires, 2, TypeFields)
  let provides =
    format_comments(item.provides_comments, "  ")
    <> "  Provides "
    <> format_struct(item.provides, 2, LiteralFields)

  comments <> name_line <> "\n" <> requires <> "\n" <> provides
}

fn format_expectation_type(
  expectation_type: option.Option(ast.ExpectationType),
) -> String {
  case expectation_type {
    option.Some(ast.SuccessRateType) -> " success_rate"
    option.Some(ast.TimeSliceType) -> " time_slice"
    option.None -> ""
  }
}

fn format_expect_item(item: ExpectItem) -> String {
  let comments = format_comments(item.leading_comments, "")
  let name_line =
    "\"" <> item.name <> "\"" <> format_extends(item.extends) <> ":"

  let assumes_section = case item.assumes {
    option.Some(a) -> "\n" <> format_assumes(a)
    option.None -> ""
  }

  let guarantees_line = "\n  " <> format_guarantees(item.guarantees)

  let body_comments = case item.body_comments {
    [] -> ""
    body -> "\n" <> string.drop_end(format_comments(body, "  "), 1)
  }

  let escalates_lines =
    item.escalates
    |> list.map(fn(e) { "\n" <> format_escalates(e) })
    |> string.concat

  comments
  <> name_line
  <> body_comments
  <> assumes_section
  <> guarantees_line
  <> escalates_lines
}

fn format_escalates(e: ast.Escalates) -> String {
  let targets =
    e.targets
    |> list.map(fn(t) { "\"" <> t <> "\"" })
    |> string.join(", ")
  format_comments(e.leading_comments, "  ")
  <> "  Escalates "
  <> format_alert_kind(e.kind)
  <> "to "
  <> targets
}

fn format_alert_kind(kind: option.Option(ast.AlertKind)) -> String {
  case kind {
    option.None -> ""
    option.Some(ast.Burn(option.None)) -> "burn "
    option.Some(ast.Burn(option.Some(c))) ->
      "burn when above "
      <> format_amount(c.rate)
      <> "x for "
      <> format_duration_literal(c.window)
      <> " "
    option.Some(ast.Silence(option.None)) -> "silence "
    option.Some(ast.Silence(option.Some(d))) ->
      "silence when longer than " <> format_duration_literal(d) <> " "
  }
}

fn format_assumes(a: ast.Assumes) -> String {
  let header = "  Assumes:"
  let dep_lines =
    a.deps
    |> list.map(format_dependency_line)
    |> string.join("\n")
  let body = case dep_lines {
    "" -> ""
    _ -> "\n" <> dep_lines
  }
  let trailing = case a.trailing_comments {
    [] -> ""
    _ -> "\n" <> format_comments(a.trailing_comments, "    ")
  }
  header <> body <> trailing
}

fn format_dependency_line(d: ast.Dependency) -> String {
  let kind = case d.kind {
    ast.HardDep -> "hard"
    ast.SoftDep -> "soft"
  }
  let leading = format_comments(d.leading_comments, "    ")
  leading <> "    " <> kind <> " dependency on \"" <> d.target <> "\""
}

fn format_guarantees(g: ast.Guarantees) -> String {
  let head = "Guarantees " <> float.to_string(g.threshold) <> "%"
  let below = case g.below {
    option.Some(d) -> " below " <> format_duration_literal(d)
    option.None -> ""
  }
  let window = " over " <> format_duration_literal(g.window) <> " window"
  let measured = case g.measured_by {
    option.Some(mb) ->
      " as measured by \""
      <> mb.measurement
      <> "\" with: "
      <> format_struct(mb.with_args, 2, LiteralFields)
    option.None -> ""
  }
  head <> below <> window <> measured
}

fn format_duration_literal(d: ast.DurationLiteral) -> String {
  format_amount(d.amount) <> d.unit
}

/// Renders the magnitude of a duration. Whole numbers drop the trailing ".0"
/// so `30d` round-trips cleanly; fractional values keep their decimal form.
fn format_amount(f: Float) -> String {
  let rounded = int.to_float(float.round(f))
  case rounded == f {
    True -> int.to_string(float.round(f))
    False -> float.to_string(f)
  }
}

fn format_extends(extends: List(String)) -> String {
  case extends {
    [] -> ""
    names -> " extends [" <> string.join(names, ", ") <> "]"
  }
}

fn format_struct(s: Struct, indent: Int, context: FieldContext) -> String {
  let has_field_comments =
    list.any(s.fields, fn(f) { f.leading_comments != [] })
  let has_trailing_comments = s.trailing_comments != []
  let has_any_comments = has_field_comments || has_trailing_comments
  case s.fields {
    [] ->
      case has_trailing_comments {
        True ->
          "{\n"
          <> format_comments(
            s.trailing_comments,
            string.repeat(" ", indent + 2),
          )
          <> string.repeat(" ", indent)
          <> "}"
        False -> "{}"
      }
    fields -> {
      // Force multiline if any comments are present
      use <- bool.guard(
        has_any_comments,
        format_struct_multiline(s, indent + 2, context),
      )
      let inline = format_struct_inline(fields, context)
      let prefix_len = indent + 10
      // Prefer inline when it fits within 80 columns. Same as
      // `string.length(inline) + prefix_len < 80` without walking long strings.
      use <- bool.guard(
        string.slice(inline, 0, 79 - prefix_len) == inline,
        inline,
      )
      format_struct_multiline(s, indent + 2, context)
    }
  }
}

fn format_struct_inline(fields: List(Field), context: FieldContext) -> String {
  let field_strs =
    fields
    |> list.map(fn(f) { format_field(f, 0, context) })
  "{ " <> string.join(field_strs, ", ") <> " }"
}

fn format_struct_multiline(
  s: Struct,
  indent: Int,
  context: FieldContext,
) -> String {
  let indent_str = string.repeat(" ", indent)
  let field_lines =
    s.fields
    |> list.map(fn(f) {
      let comments = format_comments(f.leading_comments, indent_str)
      comments <> indent_str <> format_field(f, indent, context)
    })

  let trailing = format_comments(s.trailing_comments, indent_str)

  "{\n"
  <> string.join(field_lines, ",\n")
  <> "\n"
  <> trailing
  <> string.repeat(" ", indent - 2)
  <> "}"
}

fn format_field(f: Field, indent: Int, context: FieldContext) -> String {
  case f.value {
    TypeValue(t) -> f.name <> ": " <> format_type(t)
    LiteralValue(l) -> f.name <> ": " <> format_literal(l, indent, context)
  }
}

fn format_type(t: ParsedType) -> String {
  case t {
    ParsedPrimitive(p) -> format_primitive_type(p)
    ParsedCollection(c) -> format_collection_type(c)
    ParsedModifier(m) -> format_modifier_type(m)
    ParsedRefinement(r) -> format_refinement_type(r)
    ParsedTypeAliasRef(name) -> name
    ParsedRecord(fields) -> format_record_type(fields)
  }
}

fn format_primitive_type(p: PrimitiveTypes) -> String {
  case p {
    Boolean -> "Boolean"
    StringType -> "String"
    NumericType(n) ->
      case n {
        Integer -> "Integer"
        Float -> "Float"
        Percentage -> "Percentage"
      }
    SemanticType(s) ->
      case s {
        URL -> "URL"
      }
  }
}

fn format_collection_type(c: CollectionTypes(ParsedType)) -> String {
  case c {
    ListType(inner) -> "List(" <> format_type(inner) <> ")"
    Dict(key, value) ->
      "Dict(" <> format_type(key) <> ", " <> format_type(value) <> ")"
  }
}

fn format_record_type(fields: dict.Dict(String, ParsedType)) -> String {
  let field_strs =
    fields
    |> dict.to_list
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.map(fn(pair) { pair.0 <> ": " <> format_type(pair.1) })
  "{ " <> string.join(field_strs, ", ") <> " }"
}

fn format_modifier_type(m: ModifierTypes(ParsedType)) -> String {
  case m {
    Optional(inner) -> "Optional(" <> format_type(inner) <> ")"
    Defaulted(inner, default_val) ->
      "Defaulted("
      <> format_type(inner)
      <> ", "
      <> format_default_value(inner, default_val)
      <> ")"
  }
}

/// The parser flattens list defaults to `"[a, b]"`, so string elements have
/// to be split back out and quoted individually.
fn format_default_value(inner: ParsedType, val: String) -> String {
  case inner {
    ParsedCollection(ListType(element)) ->
      "["
      <> types.parse_list_default_string(val)
      |> list.map(quote_if_string_type(element, _))
      |> string.join(", ")
      <> "]"
    _ -> quote_if_string_type(inner, val)
  }
}

fn quote_if_string_type(inner: ParsedType, val: String) -> String {
  let quote = case inner {
    // Type aliases can't be resolved at format time, so check whether the
    // value itself looks like a non-numeric, non-boolean literal.
    ParsedTypeAliasRef(_) -> value_needs_quoting(val)
    _ -> needs_string_quoting(inner)
  }
  use <- bool.guard(quote, "\"" <> val <> "\"")
  val
}

fn needs_string_quoting(t: ParsedType) -> Bool {
  case t {
    ParsedPrimitive(StringType) -> True
    ParsedPrimitive(SemanticType(_)) -> True
    ParsedRefinement(OneOf(inner, _)) -> needs_string_quoting(inner)
    ParsedRefinement(InclusiveRange(inner, _, _)) -> needs_string_quoting(inner)
    ParsedModifier(Defaulted(inner, _)) -> needs_string_quoting(inner)
    ParsedRecord(_) -> False
    _ -> False
  }
}

/// A default value needs quoting if it isn't a number, boolean, or percentage literal.
fn value_needs_quoting(val: String) -> Bool {
  case val {
    "true" | "false" -> False
    _ -> {
      // Strip % suffix for percentage literals
      let cleaned = case string.ends_with(val, "%") {
        True -> string.drop_end(val, 1)
        False -> val
      }
      case int.parse(cleaned) {
        Ok(_) -> False
        Error(_) ->
          case float.parse(cleaned) {
            Ok(_) -> False
            Error(_) -> True
          }
      }
    }
  }
}

fn format_refinement_type(r: RefinementTypes(ParsedType)) -> String {
  case r {
    OneOf(inner, values) -> {
      let quote = needs_string_quoting(inner)
      let sorted_vals =
        values
        |> set.to_list
        |> list.sort(string.compare)
        |> list.map(fn(v) {
          use <- bool.guard(quote, "\"" <> v <> "\"")
          v
        })
        |> string.join(", ")
      format_type(inner) <> " { x | x in { " <> sorted_vals <> " } }"
    }
    InclusiveRange(inner, low, high) ->
      format_type(inner) <> " { x | x in ( " <> low <> ".." <> high <> " ) }"
  }
}

fn format_literal(l: Literal, indent: Int, context: FieldContext) -> String {
  case l {
    LiteralString(s) -> "\"" <> s <> "\""
    LiteralInteger(i) -> int.to_string(i)
    LiteralFloat(f) -> float.to_string(f)
    LiteralPercentage(f) -> float.to_string(f) <> "%"
    LiteralDuration(amount, unit) -> float.to_string(amount) <> unit
    LiteralTrue -> "true"
    LiteralFalse -> "false"
    LiteralList(elements) -> format_literal_list(elements, indent, context)
    LiteralStruct(fields, trailing_comments) ->
      format_struct(
        Struct(fields, trailing_comments: trailing_comments),
        indent,
        context,
      )
  }
}

fn format_literal_list(
  elements: List(Literal),
  indent: Int,
  context: FieldContext,
) -> String {
  let element_strs =
    elements
    |> list.map(fn(e) { format_literal(e, indent, context) })
  "[" <> string.join(element_strs, ", ") <> "]"
}
