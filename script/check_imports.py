#!/usr/bin/env python3
# SwiftPM's import check accepts dependencies reached through another target.
import json
import re
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
package = json.loads(subprocess.check_output(
    ["swift", "package", "--disable-sandbox", "describe", "--type", "json"], cwd=root
))
imports = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?"
    r"import\s+(?:\w+\s+)?(CrossBar\w*)\b"
)
failed = False
for target in package["targets"]:
    dependencies = target.get("target_dependencies", [])
    for source in target["sources"]:
        path = Path(target["path"]) / source
        if path.suffix != ".swift":
            continue
        for number, line in enumerate((root / path).read_text().splitlines(), 1):
            match = imports.match(line)
            if match and match[1] not in dependencies:
                print(f"{path}:{number}: {target['name']} must declare {match[1]} in Package.swift", file=sys.stderr)
                failed = True
sys.exit(failed)
