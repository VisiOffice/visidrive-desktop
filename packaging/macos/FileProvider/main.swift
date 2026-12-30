import Foundation

// Entry point for the macOS File Provider App Extension (.appex).
// Uses NSExtensionMain to hand control over to Apple's FileProvider XPC runtime.
@_silgen_name("NSExtensionMain")
func NSExtensionMain(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

vd_fp_init()
exit(NSExtensionMain(CommandLine.argc, CommandLine.unsafeArgv))
