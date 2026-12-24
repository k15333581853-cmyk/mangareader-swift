"""Require positive XCTest execution evidence, including in legacy bash runners."""
import argparse
from pathlib import Path
import re

parser = argparse.ArgumentParser()
parser.add_argument("--scope", choices=("full", "continuous", "downloads", "turns", "strip", "features", "directory", "redesign", "local-import"), default="full")
parser.add_argument("--log", required=True, type=Path)
parser.add_argument("--real-pdf", required=True, type=Path)
args = parser.parse_args()
expected = set(re.findall(r"\bfunc (test\w+)\(", Path(__file__).with_name("PageCurlUITests.swift").read_text()))
if args.scope == "continuous":
    expected = {"testNativeStrip", "testStripContinuation", "testStripOpenMiddle", "testVolumeContents", "testDanmakuBinding"}
if args.scope == "downloads":
    expected = {"testDefaultVerticalReading", "testEbookLibrary", "testShelfDownloadMenu", "testWebDAVDownloadThenImport", "testWebDAVMusicGroup", "testStripContinuation"}
if args.scope == "turns":
    expected = {"testDefaultVerticalReading", "testEbookLibrary"}
if args.scope == "strip":
    expected = {"testSharedComicResolution", "testBasicStripScreenWidth", "testContinuousStripAutomaticReading", "testLargePDFStripRendersAtDisplayResolution", "testSupplied567PagePDF"}
if args.scope == "features":
    expected = {"testEnhancementImageControls", "testEnhancementPDFControls", "testLibraryManagement", "testDefaultVerticalReading", "testStorageManagement", "testSmoothingImages", "testSmoothingPDF"}
if args.scope == "local-import":
    expected = {"testLocalPickerPDF", "testLocalBatchPickerPDF", "testViewPDFImportedFromLocalInbox"}
if args.scope == "redesign":
    expected = {"testAudioShelves", "testEbookLibrary", "testReaderRedesign", "testVolumeContents", "testLibraryManagement", "testStorageManagement", "testDefaultVerticalReading"}
if args.scope == "directory":
    expected = {"testLibraryManagement"}
if not args.real_pdf.is_file():
    expected.discard("testSupplied567PagePDF")
if not args.log.is_file():
    raise SystemExit("FAIL: XCTest execution log was not produced")
log = args.log.read_text(errors="replace")
passed = set(re.findall(r"Test Case '-\[[^\]]+ (test\w+)\]' passed", log))
failed = set(re.findall(r"Test Case '-\[[^\]]+ (test\w+)\]' failed", log))
missing = expected - passed
if not expected or missing or failed or "** TEST SUCCEEDED **" not in log:
    raise SystemExit(f"FAIL: missing passed tests={sorted(missing)}, failed tests={sorted(failed)}")
print(f"PASS: {len(expected)} required UI tests executed and passed: {', '.join(sorted(expected))}")
