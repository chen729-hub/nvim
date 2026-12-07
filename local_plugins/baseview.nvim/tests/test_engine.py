from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))

from baseview_engine import EngineError, FormulaResolver, evaluate, render_base


ROOT = Path(__file__).resolve().parents[1]

FORMULAS = {
    "类别": 'if(file.folder.contains("防御技术"), "🔵 防御技术", if(file.folder.contains("攻击技术"), "🔴 攻击技术", "🟢 基础知识"))',
    "一级分类": 'file.folder.split("/").slice(3).map(if(value.slice(2,3) == " ", value.slice(3), if(value.slice(1,2) == " ", value.slice(2), value)).trim()).slice(0,1).join("")',
    "二级分类": 'file.folder.split("/").slice(3).map(if(value.slice(2,3) == " ", value.slice(3), if(value.slice(1,2) == " ", value.slice(2), value)).trim()).slice(1,2).join("")',
    "三级分类": 'file.folder.split("/").slice(3).map(if(value.slice(2,3) == " ", value.slice(3), if(value.slice(1,2) == " ", value.slice(2), value)).trim()).slice(2,3).join("")',
    "四级分类": 'file.folder.split("/").slice(3).map(if(value.slice(2,3) == " ", value.slice(3), if(value.slice(1,2) == " ", value.slice(2), value)).trim()).slice(3,4).join("")',
    "分类路径": 'file.folder.split("/").slice(3).map(if(value.slice(2,3) == " ", value.slice(3), if(value.slice(1,2) == " ", value.slice(2), value)).trim()).join(" › ")',
    "更新状态": 'if((now() - file.mtime).days < 14, "🟢 近期更新", if((now() - file.mtime).days < 90, "🟡 一般", "⚪ 长期未动"))',
    "笔记": 'link(file.path, if(title, title, if(file.basename.slice(2,3) == " ", file.basename.slice(3), if(file.basename.slice(1,2) == " ", file.basename.slice(2), file.basename))))',
}


class ExpressionTests(unittest.TestCase):
    def test_actual_chinese_formula_expressions(self) -> None:
        context = {
            "file": {
                "path": "计算机/2 网络攻防/3 攻击技术/07 后渗透/笔记.md",
                "folder": "计算机/2 网络攻防/3 攻击技术/07 后渗透阶段/2 系统权限与后门/linux提权",
                "basename": "8 内核与软件漏洞",
                "mtime": datetime(2026, 1, 1),
            },
            "title": "",
            "_now": datetime(2026, 1, 10),
        }
        formulas = FormulaResolver(FORMULAS, context, set())
        self.assertEqual(formulas.value("类别"), "🔴 攻击技术")
        self.assertEqual(formulas.value("一级分类"), "后渗透阶段")
        self.assertEqual(formulas.value("二级分类"), "系统权限与后门")
        self.assertEqual(formulas.value("三级分类"), "linux提权")
        self.assertEqual(formulas.value("四级分类"), "")
        self.assertEqual(formulas.value("分类路径"), "后渗透阶段 › 系统权限与后门 › linux提权")
        self.assertEqual(formulas.value("更新状态"), "🟢 近期更新")
        link = formulas.value("笔记")
        self.assertEqual((link.path, link.label), (context["file"]["path"], "内核与软件漏洞"))

    def test_date_thresholds_use_elapsed_calendar_days(self) -> None:
        expr = FORMULAS["更新状态"]
        now = datetime(2026, 1, 1, 12)
        for age, expected in ((13, "🟢 近期更新"), (14, "🟡 一般"), (89, "🟡 一般"), (90, "⚪ 长期未动")):
            result = evaluate(expr, {"file": {"mtime": now - timedelta(days=age)}, "_now": now})
            self.assertEqual(result, expected)

    def test_if_is_lazy_and_unknown_code_is_rejected(self) -> None:
        self.assertEqual(evaluate('if(true, "安全", run("echo bad"))', {}), "安全")
        with self.assertRaisesRegex(EngineError, "function .* is unsupported"):
            evaluate('__import__("os").system("id")', {})

    def test_null_property_comparison_and_safe_filter_expression(self) -> None:
        self.assertFalse(evaluate("score >= 4", {"score": None}))
        self.assertTrue(evaluate("score >= 4", {"score": 5}))


class RenderTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.vault = Path(self.tmp.name) / "vault"
        self.vault.mkdir()
        self.base = self.vault / "测试.base"
        self.write_note("计算机/2 网络攻防/3 攻击技术/07 后渗透/甲.md", "title: 甲笔记\n重要程度: 5\ntags:\n  - 渗透\n已复核: true\n")
        self.write_note("计算机/2 网络攻防/2 防御技术/04 检测/乙.md", "title: 乙笔记\n重要程度: 2\ntags: [检测, 防御]\n已复核: false\n")
        self.write_note("计算机/2 网络攻防/1 基础知识/02 基础/丙.md", "重要程度: 4\ntags: []\n")
        self.write_note("其他/无关.md", "重要程度: 9\n")
        (self.vault / ".obsidian").mkdir()
        (self.vault / ".obsidian" / "ignore.md").write_text("重要程度: 100", encoding="utf-8")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def write_note(self, rel: str, metadata: str) -> None:
        path = self.vault / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"---\n{metadata}---\n正文内容\n", encoding="utf-8")

    def write_base(self, views: list[dict], filters: dict | None = None) -> None:
        import yaml

        config = {"formulas": FORMULAS, "properties": {"重要程度": {"displayName": "⭐ 重要程度"}}, "views": views}
        if filters is not None:
            config["filters"] = filters
        self.base.write_text(yaml.safe_dump(config, allow_unicode=True, sort_keys=False), encoding="utf-8")

    def test_filters_formulas_unicode_grouping_sort_and_limit(self) -> None:
        self.write_base([
            {
                "type": "table",
                "name": "全部",
                "groupBy": {"property": "formula.类别", "direction": "ASC"},
                "order": ["formula.笔记", "formula.类别", "重要程度", "tags", "已复核"],
                "sort": [{"property": "重要程度", "direction": "DESC"}],
                "limit": 2,
            }
        ], {"and": ['file.folder.contains("2 网络攻防")']})
        result = render_base(self.base, self.vault)
        self.assertEqual((result["total"], result["filtered"], result["shown"]), (3, 3, 2))
        self.assertEqual([row["group"] for row in result["rows"]], ["🔴 攻击技术", "🔵 防御技术"])
        self.assertEqual(result["rows"][0]["cells"], ["甲笔记", "🔴 攻击技术", "5", "渗透", "true"])
        self.assertEqual(result["rows"][0]["cell_links"][0], [{
            "first": 1,
            "last": len("甲笔记".encode("utf-8")),
            "target": "计算机/2 网络攻防/3 攻击技术/07 后渗透/甲.md",
            "kind": "wiki",
        }])
        self.assertTrue(Path(result["rows"][0]["path"]).is_absolute())
        self.assertEqual(result["columns"][2]["label"], "⭐ 重要程度")
        self.assertEqual(result["warnings"], [])

    def test_view_filter_search_and_cli_limit_are_distinct_counts(self) -> None:
        self.write_base([
            {"type": "table", "name": "攻击", "filters": {"and": ['file.folder.contains("攻击技术")']}, "order": ["title"]},
            {"type": "table", "name": "高分", "filters": ['重要程度 >= 4'], "order": ["title"]},
        ])
        result = render_base(self.base, self.vault, view_index=1, search="甲", sort="重要程度", direction="DESC")
        self.assertEqual(result["view"]["name"], "高分")
        self.assertEqual((result["total"], result["filtered"], result["shown"]), (3, 1, 1))
        self.assertEqual(result["rows"][0]["cells"], ["甲笔记"])

    def test_link_list_preserves_each_destination_and_byte_range(self) -> None:
        import yaml

        self.write_note("链接.md", "refs: [甲, 乙]\n")
        self.write_base([{"type": "table", "order": ["formula.references"]}], {"and": ['file.basename == "链接"']})
        config = yaml.safe_load(self.base.read_text(encoding="utf-8"))
        config["formulas"]["references"] = 'refs.map(link(value, "名" + value))'
        self.base.write_text(yaml.safe_dump(config, allow_unicode=True), encoding="utf-8")
        row, = render_base(self.base, self.vault)["rows"]
        self.assertEqual(row["cells"], ["名甲, 名乙"])
        self.assertEqual(row["cell_links"], [[
            {"first": 1, "last": 6, "target": "甲", "kind": "wiki"},
            {"first": 9, "last": 14, "target": "乙", "kind": "wiki"},
        ]])

    def test_missing_properties_and_unsupported_formula_are_reported(self) -> None:
        self.write_base([{"type": "table", "name": "空值", "order": ["missing", "formula.bad"]}])
        import yaml

        config = yaml.safe_load(self.base.read_text(encoding="utf-8"))
        config["formulas"]["bad"] = 'exec("unsafe")'
        self.base.write_text(yaml.safe_dump(config, allow_unicode=True, sort_keys=False), encoding="utf-8")
        result = render_base(self.base, self.vault, search="甲")
        self.assertEqual(result["rows"][0]["cells"], ["", ""])
        self.assertTrue(any("formula.bad" in warning and "is unsupported" in warning for warning in result["warnings"]))

    def test_formula_cycle_is_visible(self) -> None:
        warnings: set[str] = set()
        resolver = FormulaResolver({"a": "formula.b", "b": "formula.a"}, {}, warnings)
        self.assertIsNone(resolver.value("a"))
        self.assertTrue(any("formula cycle" in warning for warning in warnings))

    def test_symlink_outside_vault_is_not_scanned(self) -> None:
        outside = Path(self.tmp.name) / "outside.md"
        outside.write_text("---\nimportant: true\n---\n", encoding="utf-8")
        try:
            (self.vault / "outside.md").symlink_to(outside)
        except OSError:
            self.skipTest("symlinks are unavailable")
        self.write_base([{"type": "table", "name": "All", "order": ["file.basename"]}])
        result = render_base(self.base, self.vault)
        self.assertNotIn(str(outside), [row["path"] for row in result["rows"]])


if __name__ == "__main__":
    unittest.main()
