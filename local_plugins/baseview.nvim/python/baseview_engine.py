#!/usr/bin/env python3
"""Read-only renderer for the supported subset of Obsidian Bases.

Expressions are tokenized and interpreted by a small allow-listed parser. No
Python, JavaScript, shell, or Markdown code from the vault is executed.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import sys
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from pathlib import Path
from typing import Any, Mapping

import yaml


class EngineError(Exception):
    pass


@dataclass(frozen=True)
class LinkValue:
    path: str
    label: Any


@dataclass(frozen=True)
class DurationValue:
    delta: timedelta

    @property
    def days(self) -> int:
        return self.delta.days


class FormulaNamespace:
    def __init__(self, resolver: "FormulaResolver") -> None:
        self.resolver = resolver

    def get(self, name: str) -> Any:
        return self.resolver.value(name)


class FormulaResolver:
    def __init__(self, formulas: Mapping[str, Any], context: dict[str, Any], warnings: set[str]) -> None:
        self.formulas = formulas
        self.context = context
        self.context["formula"] = FormulaNamespace(self)
        self.warnings = warnings
        self.cache: dict[str, Any] = {}
        self.stack: list[str] = []

    def value(self, name: str) -> Any:
        if name in self.cache:
            return self.cache[name]
        if name not in self.formulas:
            return None
        if name in self.stack:
            chain = " -> ".join(self.stack + [name])
            raise EngineError(f"formula cycle: {chain}")
        self.stack.append(name)
        try:
            expression = self.formulas[name]
            if not isinstance(expression, str):
                value = expression
            else:
                value = evaluate(expression, self.context)
            self.cache[name] = value
            return value
        except EngineError as exc:
            self.warnings.add(f"formula.{name}: {exc}")
            self.cache[name] = None
            return None
        finally:
            self.stack.pop()


_OPERATORS = ("==", "!=", ">=", "<=", "&&", "||", ">", "<", "+", "-", "*", "/", "%")


def _tokens(source: str) -> list[tuple[str, Any]]:
    result: list[tuple[str, Any]] = []
    i = 0
    while i < len(source):
        ch = source[i]
        if ch.isspace():
            i += 1
            continue
        if ch in "\"'":
            quote = ch
            start = i
            i += 1
            escaped = False
            while i < len(source):
                if escaped:
                    escaped = False
                elif source[i] == "\\":
                    escaped = True
                elif source[i] == quote:
                    i += 1
                    break
                i += 1
            else:
                raise EngineError("unterminated string")
            literal = source[start:i]
            if quote == '"':
                try:
                    value = json.loads(literal)
                except json.JSONDecodeError as exc:
                    raise EngineError("invalid string escape") from exc
            else:
                value = literal[1:-1].replace("\\'", "'").replace('\\"', '"').replace("\\\\", "\\")
            result.append(("literal", value))
            continue
        if ch.isdigit():
            match = re.match(r"\d+(?:\.\d+)?", source[i:])
            assert match is not None
            raw = match.group(0)
            value = float(raw) if "." in raw else int(raw)
            result.append(("literal", value))
            i += len(raw)
            continue
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < len(source) and (source[j].isalnum() or source[j] == "_"):
                j += 1
            word = source[i:j]
            if word in ("true", "false", "null"):
                result.append(("literal", {"true": True, "false": False, "null": None}[word]))
            elif word in ("and", "or", "not"):
                result.append(("op", {"and": "&&", "or": "||", "not": "!"}[word]))
            else:
                result.append(("name", word))
            i = j
            continue
        if ch in "().,!":
            result.append(("punct", ch))
            i += 1
            continue
        operator = next((op for op in _OPERATORS if source.startswith(op, i)), None)
        if operator:
            result.append(("op", operator))
            i += len(operator)
            continue
        raise EngineError(f"unsupported character {ch!r}")
    result.append(("eof", None))
    return result


class ExpressionParser:
    def __init__(self, source: str) -> None:
        self.source = source
        self.tokens = _tokens(source)
        self.pos = 0

    def current(self) -> tuple[str, Any]:
        return self.tokens[self.pos]

    def take(self) -> tuple[str, Any]:
        token = self.current()
        self.pos += 1
        return token

    def accept(self, value: str) -> bool:
        if self.current()[1] == value:
            self.pos += 1
            return True
        return False

    def expect(self, value: str) -> None:
        if not self.accept(value):
            raise EngineError(f"expected {value!r} in {self.source!r}")

    def parse(self) -> Any:
        node = self.parse_or()
        if self.current()[0] != "eof":
            raise EngineError(f"unexpected token {self.current()[1]!r}")
        return node

    def parse_or(self) -> Any:
        node = self.parse_and()
        while self.current()[1] == "||":
            self.take()
            node = ("binary", "||", node, self.parse_and())
        return node

    def parse_and(self) -> Any:
        node = self.parse_compare()
        while self.current()[1] == "&&":
            self.take()
            node = ("binary", "&&", node, self.parse_compare())
        return node

    def parse_compare(self) -> Any:
        node = self.parse_add()
        while self.current()[1] in ("==", "!=", ">", "<", ">=", "<="):
            op = self.take()[1]
            node = ("binary", op, node, self.parse_add())
        return node

    def parse_add(self) -> Any:
        node = self.parse_multiply()
        while self.current()[1] in ("+", "-"):
            op = self.take()[1]
            node = ("binary", op, node, self.parse_multiply())
        return node

    def parse_multiply(self) -> Any:
        node = self.parse_unary()
        while self.current()[1] in ("*", "/", "%"):
            op = self.take()[1]
            node = ("binary", op, node, self.parse_unary())
        return node

    def parse_unary(self) -> Any:
        if self.current()[1] in ("!", "+", "-"):
            op = self.take()[1]
            return ("unary", op, self.parse_unary())
        return self.parse_postfix()

    def parse_postfix(self) -> Any:
        kind, value = self.take()
        if kind == "literal":
            node = ("literal", value)
        elif kind == "name":
            node = ("name", value)
        elif value == "(":
            node = self.parse_or()
            self.expect(")")
        else:
            raise EngineError(f"expected a value, got {value!r}")

        while True:
            if self.accept("."):
                kind, member = self.take()
                if kind != "name":
                    raise EngineError("expected a property name after '.'")
                node = ("member", node, member)
            elif self.accept("("):
                args = []
                if not self.accept(")"):
                    while True:
                        args.append(self.parse_or())
                        if self.accept(")"):
                            break
                        self.expect(",")
                node = ("call", node, args)
            else:
                return node


def _lookup(context: Mapping[str, Any], name: str) -> Any:
    return context.get(name)


def _member(target: Any, name: str) -> Any:
    if isinstance(target, FormulaNamespace):
        return target.get(name)
    if isinstance(target, Mapping):
        return target.get(name)
    if isinstance(target, DurationValue) and name == "days":
        return target.days
    if isinstance(target, datetime) and name in ("year", "month", "day", "hour", "minute", "second"):
        return getattr(target, name)
    raise EngineError(f"property {name!r} is unsupported on {type(target).__name__}")


def _call(node: Any, context: Mapping[str, Any]) -> Any:
    target_node, arg_nodes = node[1], node[2]
    if target_node[0] == "name":
        function = target_node[1]
        if function == "if":
            if len(arg_nodes) != 3:
                raise EngineError("if() requires 3 arguments")
            return _eval(arg_nodes[1] if _eval(arg_nodes[0], context) else arg_nodes[2], context)
        if function == "now":
            if arg_nodes:
                raise EngineError("now() takes no arguments")
            return context.get("_now", datetime.now())
        if function == "link":
            if len(arg_nodes) not in (1, 2):
                raise EngineError("link() requires 1 or 2 arguments")
            values = [_eval(arg, context) for arg in arg_nodes]
            return LinkValue(str(values[0] or ""), values[1] if len(values) > 1 else values[0])
        raise EngineError(f"function {function!r} is unsupported")

    if target_node[0] != "member":
        raise EngineError("only allow-listed functions and methods can be called")
    receiver = _eval(target_node[1], context)
    method = target_node[2]
    if method == "map":
        if len(arg_nodes) != 1:
            raise EngineError("map() requires 1 argument")
        if receiver is None:
            return []
        if not isinstance(receiver, (list, tuple, str)):
            raise EngineError("map() requires a list or string")
        mapped = []
        for item in receiver:
            nested = dict(context)
            nested["value"] = item
            mapped.append(_eval(arg_nodes[0], nested))
        return mapped

    args = [_eval(arg, context) for arg in arg_nodes]
    if method == "contains":
        if len(args) != 1:
            raise EngineError("contains() requires 1 argument")
        if receiver is None:
            return False
        if isinstance(receiver, (str, list, tuple, dict)):
            return args[0] in receiver
    elif method == "split":
        if len(args) != 1 or not isinstance(receiver, str):
            raise EngineError("split() requires a string receiver and separator")
        return receiver.split(str(args[0]))
    elif method == "slice":
        if len(args) not in (1, 2) or not isinstance(receiver, (str, list, tuple)):
            raise EngineError("slice() requires a string/list and start, optional end")
        start = int(args[0])
        end = int(args[1]) if len(args) == 2 else None
        return receiver[start:end]
    elif method == "join":
        if len(args) != 1 or not isinstance(receiver, (list, tuple)):
            raise EngineError("join() requires a list and separator")
        return str(args[0]).join("" if item is None else str(item) for item in receiver)
    elif method == "trim":
        if args or not isinstance(receiver, str):
            raise EngineError("trim() requires a string receiver and no arguments")
        return receiver.strip()
    elif method == "lower":
        if args or not isinstance(receiver, str):
            raise EngineError("lower() requires a string receiver and no arguments")
        return receiver.lower()
    elif method == "upper":
        if args or not isinstance(receiver, str):
            raise EngineError("upper() requires a string receiver and no arguments")
        return receiver.upper()
    raise EngineError(f"method {method!r} is unsupported on {type(receiver).__name__}")


def _eval(node: Any, context: Mapping[str, Any]) -> Any:
    kind = node[0]
    if kind == "literal":
        return node[1]
    if kind == "name":
        return _lookup(context, node[1])
    if kind == "member":
        return _member(_eval(node[1], context), node[2])
    if kind == "call":
        return _call(node, context)
    if kind == "unary":
        op, value = node[1], _eval(node[2], context)
        return not bool(value) if op == "!" else (+value if op == "+" else -value)
    if kind == "binary":
        op, left_node, right_node = node[1], node[2], node[3]
        left = _eval(left_node, context)
        if op == "&&":
            return bool(left) and bool(_eval(right_node, context))
        if op == "||":
            return bool(left) or bool(_eval(right_node, context))
        right = _eval(right_node, context)
        if op == "==":
            return left == right
        if op == "!=":
            return left != right
        if op == ">":
            return left is not None and right is not None and left > right
        if op == "<":
            return left is not None and right is not None and left < right
        if op == ">=":
            return left is not None and right is not None and left >= right
        if op == "<=":
            return left is not None and right is not None and left <= right
        if op == "+":
            return left + right
        if op == "-":
            if isinstance(left, datetime) and isinstance(right, datetime):
                return DurationValue(left - right)
            return left - right
        if op == "*":
            return left * right
        if op == "/":
            return left / right
        if op == "%":
            return left % right
    raise EngineError("invalid expression")


def evaluate(expression: str, context: Mapping[str, Any]) -> Any:
    """Evaluate a restricted Obsidian-style expression without eval()."""
    if not isinstance(expression, str):
        return expression
    tree = ExpressionParser(expression).parse()
    try:
        return _eval(tree, context)
    except EngineError:
        raise
    except (ArithmeticError, TypeError, ValueError, OverflowError) as exc:
        raise EngineError(str(exc) or type(exc).__name__) from exc


def _read_yaml(path: Path, *, frontmatter: bool = False) -> Any:
    text = path.read_text(encoding="utf-8")
    if frontmatter:
        lines = text.splitlines()
        if not lines or lines[0].strip() != "---":
            return {}
        try:
            end = next(i for i, line in enumerate(lines[1:], 1) if line.strip() in ("---", "..."))
        except StopIteration:
            return {}
        text = "\n".join(lines[1:end])
    return yaml.safe_load(text) if text.strip() else {}


def _display(value: Any, links: list[dict[str, Any]] | None = None, start: int = 1) -> str:
    if value is None:
        return ""
    if isinstance(value, LinkValue):
        label = _display(value.label)
        if links is not None and label and value.path:
            links.append({"first": start, "last": start + len(label.encode("utf-8")) - 1, "target": value.path, "kind": "wiki"})
        return label
    if isinstance(value, datetime):
        return value.strftime("%Y-%m-%d %H:%M")
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (list, tuple, set)):
        parts = []
        for item in value:
            text = _display(item, links, start)
            parts.append(text)
            if links is not None:
                start += len(text.encode("utf-8")) + 2  # ", " separator
        return ", ".join(parts)
    if isinstance(value, dict):
        return json.dumps(value, ensure_ascii=False, sort_keys=True, default=str)
    return str(value)


def _property_label(prop: str, properties: Mapping[str, Any]) -> str:
    config = properties.get(prop)
    if isinstance(config, Mapping) and config.get("displayName"):
        return str(config["displayName"])
    return prop.removeprefix("formula.")


def _property_value(prop: str, context: Mapping[str, Any]) -> Any:
    if prop.startswith("formula."):
        return _member(context.get("formula"), prop.removeprefix("formula."))
    if prop.startswith("file."):
        return _member(context.get("file"), prop.removeprefix("file."))
    return context.get(prop)


def _normalize_filter(value: Any, context: Mapping[str, Any], warnings: set[str]) -> bool:
    try:
        if value is None:
            return True
        if isinstance(value, str):
            return bool(evaluate(value, context))
        if isinstance(value, list):
            return all(_normalize_filter(item, context, warnings) for item in value)
        if not isinstance(value, Mapping):
            return bool(value)
        if "and" in value:
            children = value["and"] if isinstance(value["and"], list) else [value["and"]]
            return all(_normalize_filter(item, context, warnings) for item in children)
        if "or" in value:
            children = value["or"] if isinstance(value["or"], list) else [value["or"]]
            return any(_normalize_filter(item, context, warnings) for item in children)
        if "not" in value:
            return not _normalize_filter(value["not"], context, warnings)
        if "property" in value:
            prop = str(value["property"])
            actual = _property_value(prop, context)
            operator = str(value.get("operator", "=="))
            expected = value.get("value")
            expressions = {
                "==": lambda: actual == expected,
                "!=": lambda: actual != expected,
                ">": lambda: actual is not None and actual > expected,
                "<": lambda: actual is not None and actual < expected,
                ">=": lambda: actual is not None and actual >= expected,
                "<=": lambda: actual is not None and actual <= expected,
                "contains": lambda: expected in actual if actual is not None else False,
            }
            if operator not in expressions:
                raise EngineError(f"unsupported filter operator {operator!r}")
            return bool(expressions[operator]())
        raise EngineError("unsupported filter structure")
    except (EngineError, TypeError, ValueError) as exc:
        warnings.add(f"filter: {exc}")
        return False


def _sort_value(value: Any) -> tuple[int, Any]:
    if value is None or value == "":
        return (0, "")
    if isinstance(value, LinkValue):
        return (1, _display(value).casefold())
    if isinstance(value, datetime):
        return (2, value.timestamp())
    if isinstance(value, date):
        return (2, value.toordinal())
    if isinstance(value, bool):
        return (3, int(value))
    if isinstance(value, (int, float)):
        number = float(value)
        if math.isnan(number):
            return (0, "")
        return (3, number)
    if isinstance(value, str):
        return (4, value.casefold())
    return (5, _display(value).casefold())


def _scan_notes(vault: Path, warnings: set[str]) -> list[dict[str, Any]]:
    root = vault.resolve(strict=True)
    ignored = {".git", ".obsidian", ".trash", "node_modules", ".nvim-livesync"}
    records = []
    for directory, dirnames, filenames in os.walk(root, followlinks=False):
        current = Path(directory)
        dirnames[:] = sorted(d for d in dirnames if d not in ignored and not (current / d).is_symlink())
        for filename in sorted(filenames):
            if not filename.lower().endswith(".md"):
                continue
            path = current / filename
            try:
                resolved = path.resolve(strict=True)
                if not resolved.is_relative_to(root) or not resolved.is_file():
                    continue
                stat = resolved.stat()
                rel = resolved.relative_to(root).as_posix()
                folder = resolved.parent.relative_to(root).as_posix()
                if folder == ".":
                    folder = ""
                try:
                    frontmatter = _read_yaml(resolved, frontmatter=True)
                    if not isinstance(frontmatter, Mapping):
                        frontmatter = {}
                except (OSError, UnicodeError, yaml.YAMLError) as exc:
                    warnings.add(f"{rel}: frontmatter: {exc}")
                    frontmatter = {}
                mtime = datetime.fromtimestamp(stat.st_mtime)
                ctime = datetime.fromtimestamp(stat.st_ctime)
                basename = resolved.stem
                name = resolved.name
                file_props = {
                    "path": rel,
                    "folder": folder,
                    "name": name,
                    "basename": basename,
                    "ext": resolved.suffix.removeprefix("."),
                    "size": stat.st_size,
                    "mtime": mtime,
                    "ctime": ctime,
                }
                context: dict[str, Any] = dict(frontmatter)
                context.update({
                    "file": file_props,
                    "title": frontmatter.get("title") or basename,
                    "_now": datetime.now(),
                })
                records.append({"path": resolved, "rel": rel, "context": context})
            except (OSError, ValueError) as exc:
                warnings.add(f"{path}: {exc}")
    return records


def _filters_for_base(base: Mapping[str, Any], view: Mapping[str, Any]) -> list[Any]:
    result = []
    if base.get("filters") is not None:
        result.append(base["filters"])
    if view.get("filters") is not None:
        result.append(view["filters"])
    return result


def render_base(
    base_path: str | Path,
    vault_path: str | Path,
    *,
    view_index: int = 0,
    search: str | None = None,
    sort: str | None = None,
    direction: str | None = None,
) -> dict[str, Any]:
    """Render one view from a Bases file into a JSON-compatible result."""
    base_file = Path(base_path).expanduser().resolve(strict=True)
    vault = Path(vault_path).expanduser().resolve(strict=True)
    if not base_file.is_file():
        raise EngineError("base path is not a file")
    try:
        base_file.relative_to(vault)
    except ValueError as exc:
        raise EngineError("base file must be inside the vault") from exc
    try:
        base = _read_yaml(base_file)
    except (OSError, UnicodeError, yaml.YAMLError) as exc:
        raise EngineError(f"cannot read base YAML: {exc}") from exc
    if not isinstance(base, Mapping):
        raise EngineError("base file must contain a YAML mapping")
    formulas = base.get("formulas") or {}
    properties = base.get("properties") or {}
    views = base.get("views") or []
    if not isinstance(formulas, Mapping):
        raise EngineError("formulas must be a mapping")
    if not isinstance(properties, Mapping):
        raise EngineError("properties must be a mapping")
    if not isinstance(views, list) or not views:
        raise EngineError("base file has no views")
    if view_index < 0 or view_index >= len(views):
        raise EngineError(f"view index must be between 0 and {len(views) - 1}")
    view = views[view_index]
    if not isinstance(view, Mapping):
        raise EngineError("view must be a mapping")

    warnings: set[str] = set()
    records = _scan_notes(vault, warnings)
    matched = []
    for record in records:
        resolver = FormulaResolver(formulas, record["context"], warnings)
        context = record["context"]
        context["formula"] = FormulaNamespace(resolver)
        if all(_normalize_filter(item, context, warnings) for item in _filters_for_base(base, view)):
            record["resolver"] = resolver
            matched.append(record)

    total = len(matched)
    if search:
        needle = search.casefold()
        matched = [
            rec for rec in matched
            if needle in rec["rel"].casefold()
            or any(needle in _display(value).casefold() for value in rec["context"].values())
            or any(needle in _display(rec["resolver"].value(str(key))).casefold() for key in formulas)
        ]
    filtered = len(matched)

    order = view.get("order")
    if not isinstance(order, list) or not order:
        order = ["file.basename"]
    columns = [{"key": str(prop), "label": _property_label(str(prop), properties)} for prop in order]

    sort_specs = []
    if sort:
        sort_specs = [{"property": sort, "direction": (direction or "ASC").upper()}]
    elif isinstance(view.get("sort"), list):
        sort_specs = [s for s in view["sort"] if isinstance(s, Mapping) and s.get("property")]

    def sort_one(record: dict[str, Any], property_name: str) -> Any:
        return _property_value(property_name, record["context"])

    if sort_specs:
        for spec in reversed(sort_specs):
            prop = str(spec["property"])
            reverse = str(spec.get("direction", "ASC")).upper() == "DESC"
            matched.sort(key=lambda r: _sort_value(sort_one(r, prop)), reverse=reverse)
    else:
        matched.sort(key=lambda r: r["rel"].casefold())

    group_spec = view.get("groupBy")
    group_prop = str(group_spec.get("property")) if isinstance(group_spec, Mapping) and group_spec.get("property") else None
    if group_prop:
        group_reverse = str(group_spec.get("direction", "ASC")).upper() == "DESC"
        # Sorting group first and each group second keeps its members contiguous.
        group_keys: dict[str, tuple[int, Any]] = {}
        for record in matched:
            group_value = sort_one(record, group_prop)
            group_keys[record["rel"]] = _sort_value(group_value)
        matched.sort(key=lambda r: (group_keys[r["rel"]], r["rel"].casefold()), reverse=group_reverse)
        if sort_specs:
            grouped: dict[str, list[dict[str, Any]]] = {}
            for record in matched:
                group_value = _display(sort_one(record, group_prop))
                grouped.setdefault(group_value, []).append(record)
            ordered_groups = list(grouped.values())
            for rows in ordered_groups:
                for spec in reversed(sort_specs):
                    prop = str(spec["property"])
                    rows.sort(key=lambda r: _sort_value(sort_one(r, prop)), reverse=str(spec.get("direction", "ASC")).upper() == "DESC")
            matched = [record for rows in ordered_groups for record in rows]

    if isinstance(view.get("limit"), int) and view["limit"] >= 0:
        matched = matched[: view["limit"]]

    rows = []
    for record in matched:
        context = record["context"]
        cells, cell_links = [], []
        for prop in order:
            links: list[dict[str, Any]] = []
            try:
                cells.append(_display(_property_value(str(prop), context), links))
            except EngineError as exc:
                warnings.add(f"{prop}: {exc}")
                cells.append("")
            cell_links.append(links)
        group = ""
        if group_prop:
            try:
                group = _display(_property_value(group_prop, context))
            except EngineError as exc:
                warnings.add(f"groupBy {group_prop}: {exc}")
        rows.append({"path": str(record["path"]), "cells": cells, "cell_links": cell_links, "group": group})

    return {
        "base": str(base_file),
        "vault": str(vault),
        "view_index": view_index,
        "view": {"name": str(view.get("name", f"View {view_index + 1}")), "type": str(view.get("type", "table"))},
        "views": [{"name": str(item.get("name", f"View {i + 1}")), "type": str(item.get("type", "table"))} for i, item in enumerate(views) if isinstance(item, Mapping)],
        "columns": columns,
        "rows": rows,
        "total": total,
        "filtered": filtered,
        "shown": len(rows),
        "warnings": sorted(warnings),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True)
    parser.add_argument("--vault", required=True)
    parser.add_argument("--view", type=int, default=0)
    parser.add_argument("--search")
    parser.add_argument("--sort")
    parser.add_argument("--direction", choices=("ASC", "DESC"))
    args = parser.parse_args(argv)
    try:
        result = render_base(args.base, args.vault, view_index=args.view, search=args.search, sort=args.sort, direction=args.direction)
    except Exception as exc:
        print(json.dumps({"error": str(exc)}, ensure_ascii=False))
        return 1
    print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
