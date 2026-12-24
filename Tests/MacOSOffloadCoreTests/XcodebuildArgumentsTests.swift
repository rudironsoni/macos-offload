import Testing
@testable import MacOSOffloadCore

@Test func aBuildGetsTheSharedPackageFolderAndNothingElse() {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")

    let arguments = XcodebuildArguments.withSharedPackageCache(
        ["-workspace", "App.xcworkspace", "-scheme", "App", "OTHER_SWIFT_FLAGS=-DDEBUG"],
        config: config
    )

    #expect(arguments == [
        "-clonedSourcePackagesDirPath", "/Volumes/ExternalXcode/Xcode/PackageCache",
        "-workspace", "App.xcworkspace", "-scheme", "App", "OTHER_SWIFT_FLAGS=-DDEBUG"
    ])
}

@Test func theUsersOwnPathsAreNeverReplacedOrDropped() {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
    let typed = [
        "-project", "App.xcodeproj",
        "-derivedDataPath", "/tmp/old",
        "-clonedSourcePackagesDirPath", "/tmp/packages",
        "SYMROOT=/tmp/sym"
    ]

    #expect(XcodebuildArguments.withSharedPackageCache(typed, config: config) == typed)
}

@Test func aDanglingOptionIsLeftForXcodebuildToReport() {
    let config = StorageConfig(root: "/Volumes/ExternalXcode")
    let typed = ["-scheme", "App", "-clonedSourcePackagesDirPath"]

    #expect(XcodebuildArguments.withSharedPackageCache(typed, config: config) == typed)
}
