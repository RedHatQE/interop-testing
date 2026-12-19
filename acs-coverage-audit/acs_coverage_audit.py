#!/usr/bin/env python3
"""
INTEROP-9653 audit test: fails when declaration and gate-step posture disagree.
Consumes stackrox carrier JUnit files and declaration derived from INTEROP__OPP__ACS__EXPECTATION plus gate-step posture.
"""

import os
import sys
import xml.etree.ElementTree as ET
import pathlib


def extract_classification(path: pathlib.Path) -> str:
    if not path.is_file():
        return "missing-carrier"
    try:
        tree = ET.parse(path)
        root = tree.getroot()
        names = []
        for tc in root.findall(".//testcase"):
            n = tc.get("name")
            if n in ("acs-absent-by-design", "acs-required-but-absent", "acs-state-indeterminate", "acs-env-invalid", "acs-present"):
                names.append(n)
        if len(names) == 1:
            return names[0]
        if len(names) == 0:
            return "no-classification"
        return "multiple-classification:" + ",".join(names)
    except Exception as e:
        return f"parse-error:{e}"


# The gate-step producers emit exactly these posture classifications, one per
# carrier, on every exit path (stackrox-opp-readiness and stackrox-opp-smoke
# in the release step registry). acs-present is the healthy posture a
# required-lane carrier carries; a carrier without one of these names cannot
# establish posture at all.
VALID_CLASSIFICATIONS = (
    "acs-absent-by-design",
    "acs-required-but-absent",
    "acs-state-indeterminate",
    "acs-env-invalid",
    "acs-present",
)


def audit(expectation: str, readiness_path: pathlib.Path, smoke_path: pathlib.Path) -> int:
    if expectation not in ("absent-by-design", "required"):
        print(f"[audit] FAIL: expectation must be required or absent-by-design (got: '{expectation}')", file=sys.stderr)
        return 2
    class_readiness = extract_classification(readiness_path)
    class_smoke = extract_classification(smoke_path)
    print(f"[audit] expectation={expectation} readiness={class_readiness} smoke={class_smoke}")
    # Reject missing, unreadable, and ambiguous evidence before the expectation
    # checks: neither carrier may stand in as proof of agreement when it could
    # not be read or did not classify exactly one posture.
    for label, classification in (("readiness", class_readiness), ("smoke", class_smoke)):
        if classification not in VALID_CLASSIFICATIONS:
            print(f"[audit] FAIL: {label} carrier evidence is invalid ({classification}); agreement cannot be established", file=sys.stderr)
            return 1
    if expectation == "absent-by-design":
        if class_readiness != "acs-absent-by-design":
            print(f"[audit] FAIL: declaration claims absent-by-design but readiness carrier is {class_readiness}", file=sys.stderr)
            return 1
        if class_smoke != "acs-absent-by-design":
            print(f"[audit] FAIL: declaration claims absent-by-design but smoke carrier is {class_smoke}", file=sys.stderr)
            return 1
    else:
        if class_readiness == "acs-absent-by-design":
            print("[audit] FAIL: lane requires ACS but readiness carrier shows absent-by-design", file=sys.stderr)
            return 1
        if class_smoke == "acs-absent-by-design":
            print("[audit] FAIL: lane requires ACS but smoke carrier shows absent-by-design", file=sys.stderr)
            return 1
        # An indeterminate or env-invalid carrier establishes no posture, so
        # agreement cannot be confirmed on a lane that requires ACS; the
        # audit must not print PASS on unestablished posture.
        for label, classification in (("readiness", class_readiness), ("smoke", class_smoke)):
            if classification in ("acs-state-indeterminate", "acs-env-invalid"):
                print(f"[audit] FAIL: lane requires ACS but {label} carrier state is {classification}; agreement cannot be established", file=sys.stderr)
                return 1
    print("[audit] PASS: declaration and posture agree")
    return 0


def main():
    expectation = os.environ.get("INTEROP__OPP__ACS__EXPECTATION", "")
    artifact_dir = os.environ.get("ARTIFACT_DIR", "/tmp/artifacts")
    readiness = pathlib.Path(artifact_dir) / "junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml"
    smoke = pathlib.Path(artifact_dir) / "junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml"
    # Allow override for testing
    if len(sys.argv) > 1:
        readiness = pathlib.Path(sys.argv[1])
    if len(sys.argv) > 2:
        smoke = pathlib.Path(sys.argv[2])
    if len(sys.argv) > 3:
        expectation = sys.argv[3]
    rc = audit(expectation, readiness, smoke)
    sys.exit(rc)


if __name__ == "__main__":
    main()
