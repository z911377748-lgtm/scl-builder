// swift-tools-version:5.8
// 注意：SwiftPM 不支持同一 target 混用 Swift 与 Objective-C，
// 因此这里排除 SCLDylibEntry.m（该文件只用于成品 dylib 的自动入口，
// 由 build_dylib.sh 用 clang 单独编译）。
import PackageDescription

let package = Package(
  name: "SCLAlertView",
  platforms: [.iOS(.v13)],
  products: [
    .library(name: "SCLAlertView", targets: ["SCLAlertView"]),
  ],
  targets: [
    .target(
      name: "SCLAlertView",
      path: "SCLAlertView",
      exclude: ["Info.plist", "include", "BackendControl/SCLDylibEntry.m"]
    ),
  ]
)
