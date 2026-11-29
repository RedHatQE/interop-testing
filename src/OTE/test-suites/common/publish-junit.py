"""Publish one OTE suite's JUnit report without touching other suites' XML."""
import os
import re
import shutil
import sys
import tarfile
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path


def publish(source, destination):
    # Collectors must see either the old complete file or the new one.
    with tempfile.NamedTemporaryFile(dir=destination.parent, delete=False) as out:
        temp = Path(out.name)
    try:
        shutil.copyfile(source, temp)
        temp.replace(destination)
    finally:
        temp.unlink(missing_ok=True)


def main(raw, filename):
    artifacts = raw.parent
    shared = Path(os.environ["SHARED_DIR"]) if os.environ.get("SHARED_DIR") else None
    with tempfile.TemporaryDirectory() as stage:
        merged = Path(stage) / filename
        staged_raw = Path(stage) / raw.name
        shutil.copyfile(raw, staged_raw)
        tree = ET.parse(staged_raw)
        suites = tree.findall("testsuite")
        if not suites:
            raise ValueError("missing testsuite")
        template = os.environ.get("LP_IO__ET_PPP__NEW_TS_NAME")
        for suite in suites:
            if template:
                suite.set("name", re.sub(r"%%|%s", lambda m: "%" if m[0] == "%%" else suite.attrib["name"], template))
        tree.write(merged, encoding="utf-8", xml_declaration=True)
        archive = Path(stage) / (raw.stem + "-original.tgz")
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(staged_raw, arcname=raw.name)
        publish(archive, artifacts / archive.name)
        publish(merged, artifacts / filename)
        if shared:
            publish(merged, shared / filename)
    raw.unlink()


if __name__ == "__main__":
    main(Path(sys.argv[1]), sys.argv[2])
