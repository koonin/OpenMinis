#!/usr/bin/env python3
"""Check the shipping client version and execute its parser against GPT-6.2 metadata.

Fixture fields are from openai/codex codex-rs/models-manager/models.json,
checked 2026-11-18. No account credentials or live requests are used.
"""
import json
import os
import platform
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROVIDERS = ROOT / "src/ios/Providers"
FIXTURE = [{'slug': 'gpt-6.2-sol',
  'display_name': 'GPT-6.2-Sol',
  'visibility': 'list',
  'minimal_client_version': '0.166.0',
  'context_window': 500000,
  'supported_reasoning_levels': [{'effort': 'low',
                                  'description': 'Fast responses with lighter reasoning'},
                                 {'effort': 'medium',
                                  'description': 'Balances speed and reasoning depth for everyday '
                                                 'tasks'},
                                 {'effort': 'high',
                                  'description': 'Greater reasoning depth for complex problems'},
                                 {'effort': 'xhigh',
                                  'description': 'Extra high reasoning depth for complex problems'},
                                 {'effort': 'max',
                                  'description': 'Maximum reasoning depth for the hardest '
                                                 'problems'},
                                 {'effort': 'ultra',
                                  'description': 'Maximum reasoning with automatic task '
                                                 'delegation'}]},
 {'slug': 'gpt-6.2-astra',
  'display_name': 'GPT-6.2-Astra',
  'visibility': 'list',
  'minimal_client_version': '0.166.0',
  'context_window': 272000,
  'supported_reasoning_levels': [{'effort': 'low',
                                  'description': 'Fast responses with lighter reasoning'},
                                 {'effort': 'medium',
                                  'description': 'Balances speed and reasoning depth for everyday '
                                                 'tasks'},
                                 {'effort': 'high',
                                  'description': 'Greater reasoning depth for complex problems'},
                                 {'effort': 'xhigh',
                                  'description': 'Extra high reasoning depth for complex problems'},
                                 {'effort': 'max',
                                  'description': 'Maximum reasoning depth for the hardest '
                                                 'problems'},
                                 {'effort': 'ultra',
                                  'description': 'Maximum reasoning with automatic task '
                                                 'delegation'}]}]


def main():
    provider = (PROVIDERS / "OpenAI/OpenAIProvider.swift").read_text()
    version = re.search(r'static let codexClientVersion = "([0-9.]+)"', provider)[1]
    failures = []
    for model in FIXTURE:
        floor = model["minimal_client_version"]
        if tuple(map(int, version.split("."))) < tuple(map(int, floor.split("."))):
            failures.append(f'{model["slug"]} requires {floor}; app advertises {version}')

    api = (PROVIDERS / "OpenAI/OpenAIModelsAPI.swift").read_text()
    # Compile the actual production parser, not a separately maintained copy.
    parser = api[api.index("    static func parseCodexModels"):
                 api.index("    private static func performFetch")]
    harness = r'''
import Foundation
struct LLMModel {
    var id: String
    var displayName: String
    var provider: String
    var contextWindow: Int?
    var maxOutputTokens: Int?
    var supportsReasoning: Bool?
    var codexReasoningEffortValues: [String]?
    var reasoningEffortValues: [String]?
}
enum OpenAIModelsAPI {
''' + parser + r'''
}
let fixture = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let models = OpenAIModelsAPI.parseCodexModels(fixture)
precondition(Set(models.map(\.id)) == ["gpt-6.2-sol", "gpt-6.2-astra"])
precondition(models.allSatisfy { $0.supportsReasoning == true })
precondition(models.allSatisfy { $0.codexReasoningEffortValues == ["low", "medium", "high", "xhigh", "max"] })
precondition(models.first { $0.id == "gpt-6.2-sol" }?.contextWindow == 500_000)
precondition(models.first { $0.id == "gpt-6.2-astra" }?.contextWindow == 272_000)
print("PASS: production parser accepts both GPT-6.2 IDs and preserves reasoning/context")
'''
    swiftc = os.environ.get("SWIFTC", "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc")
    with tempfile.TemporaryDirectory(prefix="codex-gpt62-", dir="/private/tmp") as tmp:
        temp = Path(tmp)
        (temp / "main.swift").write_text(harness)
        hidden = dict(FIXTURE[0], slug="hidden-model", visibility="hidden")
        (temp / "models.json").write_text(json.dumps({"models": FIXTURE + [hidden]}))
        subprocess.run([swiftc, "-target", platform.machine() + "-apple-macosx15.0",
                        "-module-cache-path", str(temp / "cache"),
                        str(temp / "main.swift"), "-o", str(temp / "check")], check=True)
        subprocess.run([str(temp / "check"), str(temp / "models.json")], check=True)
    for failure in failures:
        print("FAIL:", failure)
    if failures:
        raise SystemExit(1)
    print(f"PASS: advertised version {version} meets both official minimum versions")


if __name__ == "__main__":
    main()
