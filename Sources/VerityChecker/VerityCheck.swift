import Foundation
@_exported import VerityCore
@_exported import VerityTranspiler

/// High-level entry point for verifying Swift specs, raw `.tla` specs, and embedded Swift models.
public enum VerityCheck {
    /// Transpiles a Swift source string into a `TLAModule`, `TLAConfig`, and formatted `.tla`/`.cfg` text.
    public static func transpileSwift(
        source: String,
        moduleName: String = "Spec",
        options: TranspileOptions = TranspileOptions()
    ) throws -> TranspileOutput {
        let transpiler = SwiftToTLATranspiler(options: options)
        return try transpiler.transpile(source: source, moduleName: moduleName)
    }

    /// Transpiles and model-checks a Swift source string.
    public static func checkSwift(
        source: String,
        moduleName: String = "Spec",
        transpileOptions: TranspileOptions = TranspileOptions(),
        checkOptions: ModelCheckOptions? = nil
    ) throws -> (result: ModelCheckResult, transpiled: TranspileOutput) {
        let output = try transpileSwift(source: source, moduleName: moduleName, options: transpileOptions)
        let checker = TLAModelChecker(module: output.module, config: output.config, options: checkOptions)
        let result = try checker.check()
        return (result, output)
    }

    /// Transpiles and model-checks a `.swift` file on disk.
    public static func checkSwift(
        filePath: String,
        transpileOptions: TranspileOptions = TranspileOptions(),
        checkOptions: ModelCheckOptions? = nil
    ) throws -> (result: ModelCheckResult, transpiled: TranspileOutput) {
        let url = URL(fileURLWithPath: filePath)
        let source = try String(contentsOf: url, encoding: .utf8)
        let moduleName = url.deletingPathExtension().lastPathComponent
        return try checkSwift(
            source: source,
            moduleName: moduleName,
            transpileOptions: transpileOptions,
            checkOptions: checkOptions
        )
    }

    /// Parses and model-checks raw `.tla` (and optional `.cfg`) text directly using the native Swift engine.
    public static func checkTLA(
        source: String,
        configSource: String? = nil,
        options: ModelCheckOptions? = nil
    ) throws -> (result: ModelCheckResult, module: TLAModule) {
        let module = try TLAParser.parseModule(source)
        let config = try configSource.map { try TLAConfigParser.parse($0) } ?? TLAConfig()
        let checker = TLAModelChecker(module: module, config: config, options: options)
        let result = try checker.check()
        return (result, module)
    }

    /// Parses and model-checks a `.tla` file on disk (auto-loading a sibling `.cfg` file if present).
    public static func checkTLA(
        filePath: String,
        configPath: String? = nil,
        options: ModelCheckOptions? = nil
    ) throws -> (result: ModelCheckResult, module: TLAModule) {
        let url = URL(fileURLWithPath: filePath)
        let source = try String(contentsOf: url, encoding: .utf8)
        let cfgPath = configPath ?? url.deletingPathExtension().appendingPathExtension("cfg").path
        let cfgSource: String? = if FileManager.default.fileExists(atPath: cfgPath) {
            try String(contentsOfFile: cfgPath, encoding: .utf8)
        } else {
            nil
        }
        return try checkTLA(source: source, configSource: cfgSource, options: options)
    }
}
