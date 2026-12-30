package main

import "testing"

func TestDiff(t *testing.T) {
	a, b := make([]byte, progSize), make([]byte, progSize)
	if validateDiff(a, b) == nil {
		t.Fatal("empty plan")
	}
	for _, p := range []int{0x22000, 0x77000, 0x81000, 0x82000, 0x83000, 0x84000, 0x85000, 0x86000, 0x87000, 0x88000, 0x89000, 0x8a000, 0x8b000, 0x8c000, 0x8d000, 0x8e000, 0x8f000, 0x90000} {
		b[p] = 1
	}
	if validateDiff(a, b) != nil || validateDiff(b, a) != nil {
		t.Fatal("reference sectors")
	}
	b[1] = 1
	if validateDiff(a, b) == nil {
		t.Fatal("extraneous sector")
	}
	b[1] = 0
	b[0x22000] = 0
	if validateDiff(a, b) == nil || validateDiff(a, b[:32]) == nil {
		t.Fatal("missing hook or short input")
	}
}

func TestDirection(t *testing.T) {
	if !knownPair("write", stockHash, referenceHash) || !knownPair("rollback", referenceHash, stockHash) ||
		knownPair("rollback", stockHash, referenceHash) || knownPair("write", "unknown", referenceHash) {
		t.Fatal("direction guard")
	}
}
