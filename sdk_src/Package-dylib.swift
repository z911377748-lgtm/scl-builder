// swift-tools-version:5.8
// 已弃用：成品 dylib 改由 build_dylib.sh 用 clang + swiftc 直接编译，
// 不再经过 SwiftPM（SwiftPM 不支持 Swift/ObjC 混合 target）。
// 本文件仅保留以兼容旧流程。
import PackageDescription

let package = Package(
  name: "SCLAlertView",
  platforms: [.iOS(.v13)],
  products: [
    .library(name: "SCLAlertView", type: .dynamic, targets: ["SCLAlertView"]),
  ],
  targets: [
    .target(
      name: "SCLAlertView",
      path: "SCLAlertView",
      exclude: ["Info.plist", "include", "BackendControl/SCLDylibEntry.m"]
    ),
  ]
)
