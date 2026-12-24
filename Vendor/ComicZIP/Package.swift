// swift-tools-version:5.9
import PackageDescription

// Keep the synchronous archive API for existing CBZ/EPUB imports. SwiftPM derives
// package identity from the directory name, so ComicZIP can coexist with
// Readium's different ZIPFoundation repository and its ReadiumZIPFoundation module.
// Sources and LICENSE are copied from https://github.com/weichsel/ZIPFoundation
// 0.9.21 (e7048f0569f0ba37df26f8357f560b9d25e9a284).
#if canImport(Compression)
let targets: [Target] = [
    .target(name: "ZIPFoundation", resources: [.copy("Resources/PrivacyInfo.xcprivacy")])
]
#else
// Keep the portable checks usable on Linux without colliding with Readium's CZLib target.
let targets: [Target] = [
    .systemLibrary(name: "ComicCZLib", path: "Sources/CZLib", pkgConfig: "zlib"),
    .target(name: "ZIPFoundation", dependencies: ["ComicCZLib"], exclude: ["Resources"],
            cSettings: [.define("_GNU_SOURCE", to: "1")], linkerSettings: [.linkedLibrary("z")])
]
#endif

// libjpeg-turbo 3.2.1, decode-only translation units. The C files included
// by the precision-specific wrappers must not also be compiled separately.
let readerJPEG = Target.target(name: "ReaderJPEG",
    sources: [
        "ReaderJPEG.c",
        "src/jaricom.c",
        "src/jcomapi.c",
        "src/jdapimin.c",
        "src/jdarith.c",
        "src/jdatasrc.c",
        "src/jdhuff.c",
        "src/jdicc.c",
        "src/jdinput.c",
        "src/jdlhuff.c",
        "src/jdmarker.c",
        "src/jdmaster.c",
        "src/jdphuff.c",
        "src/jerror.c",
        "src/jmemmgr.c",
        "src/jmemnobs.c",
        "src/jpeg_nbits.c",
        "src/wrapper/jdapistd-12.c",
        "src/wrapper/jdapistd-16.c",
        "src/wrapper/jdapistd-8.c",
        "src/wrapper/jdcoefct-12.c",
        "src/wrapper/jdcoefct-8.c",
        "src/wrapper/jdcolor-12.c",
        "src/wrapper/jdcolor-16.c",
        "src/wrapper/jdcolor-8.c",
        "src/wrapper/jddctmgr-12.c",
        "src/wrapper/jddctmgr-8.c",
        "src/wrapper/jddiffct-12.c",
        "src/wrapper/jddiffct-16.c",
        "src/wrapper/jddiffct-8.c",
        "src/wrapper/jdlossls-12.c",
        "src/wrapper/jdlossls-16.c",
        "src/wrapper/jdlossls-8.c",
        "src/wrapper/jdmainct-12.c",
        "src/wrapper/jdmainct-16.c",
        "src/wrapper/jdmainct-8.c",
        "src/wrapper/jdmerge-12.c",
        "src/wrapper/jdmerge-8.c",
        "src/wrapper/jdpostct-12.c",
        "src/wrapper/jdpostct-16.c",
        "src/wrapper/jdpostct-8.c",
        "src/wrapper/jdsample-12.c",
        "src/wrapper/jdsample-16.c",
        "src/wrapper/jdsample-8.c",
        "src/wrapper/jidctflt-12.c",
        "src/wrapper/jidctflt-8.c",
        "src/wrapper/jidctfst-12.c",
        "src/wrapper/jidctfst-8.c",
        "src/wrapper/jidctint-12.c",
        "src/wrapper/jidctint-8.c",
        "src/wrapper/jidctred-12.c",
        "src/wrapper/jidctred-8.c",
        "src/wrapper/jquant1-12.c",
        "src/wrapper/jquant1-8.c",
        "src/wrapper/jquant2-12.c",
        "src/wrapper/jquant2-8.c",
        "src/wrapper/jutils-12.c",
        "src/wrapper/jutils-16.c",
        "src/wrapper/jutils-8.c",
    ], publicHeadersPath: "include", cSettings: [.headerSearchPath("src")])
let package = Package(
    name: "ComicZIP",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "ZIPFoundation", targets: ["ZIPFoundation", "ReaderJPEG"])],
    targets: targets + [readerJPEG]
)
