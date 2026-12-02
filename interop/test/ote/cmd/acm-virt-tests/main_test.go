package main

import "testing"

func TestSuiteNameComponentErr(t *testing.T) {
	if err := suiteNameComponentErr("preset suite name", "cclm--smoke"); err != nil {
		t.Fatalf("cclm--smoke: %v", err)
	}
	if err := suiteNameComponentErr("tag value", "acm/cclm/acm-virt-bundle/hub-spoke"); err != nil {
		t.Fatalf("test group path: %v", err)
	}
	if err := suiteNameComponentErr("label", "acm-virt-cclm"); err != nil {
		t.Fatalf("label: %v", err)
	}
	if err := suiteNameComponentErr("tag value", "acm//cclm"); err == nil {
		t.Fatal("a value containing // was accepted")
	}
}
