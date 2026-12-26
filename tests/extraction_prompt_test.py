"""extraction_prompt() in memory.py.patched: the neutral default rule, 'none', and a user's own rule."""
import contextlib
import importlib.machinery
import importlib.util
import io
import os
import runpy
import sys
import types
import unittest
from pathlib import Path
from unittest import mock


def _stub(name: str, **attrs: object) -> None:
    module = types.ModuleType(name)
    module.__dict__.update(attrs)
    sys.modules[name] = module


def _load_memory() -> types.ModuleType:
    # only what is outside this file is faked: mem0 and the OpenMemory app
    _stub("mem0", Memory=object)
    _stub("mem0.configs")
    _stub("mem0.configs.prompts", FACT_RETRIEVAL_PROMPT="BASE")
    _stub("app")
    _stub("app.database", SessionLocal=object)
    _stub("app.models", Config=object)
    sys.dont_write_bytecode = True
    path = Path(__file__).resolve().parent.parent / "memory.py.patched"
    loader = importlib.machinery.SourceFileLoader("aetulla_memory", str(path))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


memory = _load_memory()


class ExtractionPromptTest(unittest.TestCase):
    def prompt(self, rules):
        with mock.patch.dict(os.environ):
            os.environ.pop("MEM0_EXTRACTION_RULES", None)
            if rules is not None:
                os.environ["MEM0_EXTRACTION_RULES"] = rules
            return memory.extraction_prompt()

    def test_unset_or_empty_uses_the_neutral_default(self):
        for rules in (None, ""):
            with self.subTest(rules=rules):
                self.assertEqual(self.prompt(rules), "BASE\n\nPreserve negations exactly.")

    def test_none_leaves_mem0_prompt_alone(self):
        self.assertIsNone(self.prompt("none"))

    def test_own_rule_replaces_the_default(self):
        rules = "Preserve negations exactly; Greeklish 'den/dn' = not."
        self.assertEqual(self.prompt(rules), "BASE\n\n" + rules)


class LiveCheckTest(unittest.TestCase):
    """lib/extraction_live_check.py with a fake model: what it sends, prints and documents."""

    root = Path(__file__).resolve().parent.parent

    def run_live_check(self, prompt: str) -> tuple:
        sent = []
        names = ("app", "app.utils", "app.utils.memory", "app.utils.categorization")
        fakes = {name: types.ModuleType(name) for name in names}
        fakes["app.utils.memory"].extraction_prompt = lambda: prompt
        fakes["app.utils.categorization"]._complete = (
            lambda messages: sent.append(messages[1]["content"].split("user: ", 1)[1]) or "{}")
        out = io.StringIO()
        with mock.patch.dict(sys.modules, fakes), contextlib.redirect_stdout(out):
            script = runpy.run_path(str(self.root / "lib" / "extraction_live_check.py"), run_name="__main__")
        return sent, out.getvalue(), script["__doc__"]

    def test_sentences_are_facts_about_the_user(self):
        sent = self.run_live_check("P")[0]
        self.assertEqual(len(sent), 18)
        for group, starts in ((sent[:6], ("I ",)), (sent[6:12], ("Δεν ", "Μου ")),
                              (sent[12:], ("Den ", "Dn ", "Mou "))):
            for sentence in group:
                self.assertTrue(sentence.startswith(starts), sentence)

    def test_shows_the_end_of_the_prompt_where_the_rule_is(self):
        out = self.run_live_check("x" * 200 + " RULE-AT-END")[1]
        self.assertIn("RULE-AT-END", out)

    def test_usage_shows_the_default_run_and_the_example_rule_run(self):
        doc = self.run_live_check("P")[2]
        example = (self.root / ".env.example").read_text(encoding="utf-8")
        rule = example.split('MEM0_EXTRACTION_RULES="', 1)[1].split('"', 1)[0]
        self.assertIn("-e MEM0_EXTRACTION_RULES= <mem0-container>", doc)
        self.assertIn(f'-e "MEM0_EXTRACTION_RULES={rule}" <mem0-container>', doc)


unittest.main()
