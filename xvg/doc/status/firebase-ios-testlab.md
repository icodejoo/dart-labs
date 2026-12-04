---
title: Firebase Test Lab iOS 真机冒烟（CI）
branch: xvg
owner: jelon
state: 搁置
updated: 2026-12-04
---
## 目标
没有付费 Apple 开发者账号，也没有 Mac，要在 iOS 真机上跑 `example/integration_test`。用 GitHub Actions macOS runner 编出 XCTest 包，交给 Firebase Test Lab 的免费真机跑（Spark 计划：每天 5 次真机、10 次虚拟机）。

## 依据
- Test Lab 会用它自己的证书重新签名上传的 iOS 包，所以 CI 用 `CODE_SIGNING_ALLOWED=NO` 出包。这个假设要靠首跑验证。
- **Firebase Test Lab 将于 2027-09-30 关停**（gcloud 输出里的官方提示）。后继的 Developer Device Platform 按分钟收费，没看到免费额度，也没确认支持 iOS。所以这里只做冒烟，不在它上面堆测试集。
- 可选 iOS 真机：`iphone16pro`（18.3）、`iphonese3`（18.4、26.3）。

## 云端配置（已完成，2026-12-04）
- GCP / Firebase 项目 `dart-labs-testlab`（项目号 768692145940，账号 gapkukb@gmail.com）。已开 API：testing、toolresults、storage、iam、iamcredentials、sts、cloudresourcemanager。
- 服务账号 `testlab-ci@dart-labs-testlab.iam.gserviceaccount.com`，角色：`roles/cloudtestservice.testAdmin`、`roles/firebase.analyticsViewer`、`roles/editor`。加 editor 是因为 Test Lab 的默认结果桶由 Google 托管，加不了桶级权限，只认项目编辑者；没有它就会上传失败（403 `storage.objects.create`）。Spark 计划也建不了自己的桶。
- Workload Identity pool / provider 都叫 `github`，条件 `assertion.repository=='icodejoo/dart-labs'`。没有 JSON 密钥，GitHub 里也没存 Secret。
- 本机 gcloud 装在 `E:\software\google-cloud-sdk`。12-04 在虚拟机 MediumPhone.arm API 34 上跑了一次 Android Robo，通过。

## 进度
- 12-04 Codex 写了 `.github/workflows/xvg-firebase-ios.yml`（手动触发，或推送到 xvg 分支时只要改了本文件就会触发）。`example/ios/RunnerTests` 换成官方的 `RunnerTests.m`（`INTEGRATION_TEST_IOS_RUNNER`），pbxproj 给测试目标接上 `FlutterGeneratedPluginSwiftPackage`。主会话已终审，去掉了没用的 CocoaPods 缓存（example 用的是 SPM）。

- 12-04 第 1 跑：Runner 和 RunnerTests 重复静态链接 SPM 包，编译失败；修复是去掉 RunnerTests 对这个包的链接（`6964c350`），去掉后 `@import integration_test` 照样能编过。
- 12-04 第 2 跑：上传 403，给服务账号加 editor 后重跑。
- 12-04 第 2 跑重跑：Test Lab 收了包，但 testIssues 报 "Failed to sign the iOS application or test bundle"，说明完全不签名的包不行。改成由内向外 ad-hoc 签名（`codesign --sign -`），并把 Xcode 固定到 26.2（Test Lab 只支持这个版本，runner 默认是 26.6）。workflow 失败时会自动打出 testIssues。这次重跑用掉 12-04 的 1 次真机额度。

- 12-04 第 3 跑（`8995df05`，run 47254486891）和它的重跑：签名错误消失了（本地 `codesign --verify` 通过），但两次都报 testIssues "The provided asset is invalid"，设备端每次都是 3 次 "Infrastructure error occurred"（matrix-2xxrk0htl5mp7、matrix-3awmnc00d79xq）。能稳定复现，不是偶发。到这里同一关已经修了两次，按规矩停手，等用户定方向。

- 12-04 用户选了"再试一轮"：包里只放 `Runner.app` 和 xctestrun（去掉 dSYM、swiftmodule 和 SPM 残留），日志里打印 xctestrun 方便排查，push 触发时加测 `iphonese3` / 26.3。**没改 Debug**：Flutter 的 Debug 包在 iOS 14 及以上不挂调试器会因为 JIT 起不来，所以保持 Release。这一轮再不过，就放弃 Firebase iOS。

- 12-04 瘦身后那一跑（`dba0e8d2`，run 47262486767，matrix-6iu8on4btblaa）：xctestrun 格式正常（FormatVersion 1，`IsAppHostedTestBundle` 为 true，路径都对得上），但 iPhone 16 Pro / 18.3 和 iPhone SE 3 / 26.3 都报 "The provided asset is invalid"。照事先约定**放弃 Firebase iOS**：workflow 去掉了 push 触发，只保留手动触发；`RunnerTests.m` 留着，以后在本机真机上跑 XCTest 也用得上。

## 结论
- 免费路线下，Test Lab 不接受我们 ad-hoc 签名的 Flutter iOS 测试包。推测它要求包是用 Apple 团队证书签的，再由它重签；这一点没有官方原文能证实。
- iOS 真机的其他路：AWS Device Farm 试用（1000 分钟，要绑卡）、买二手 iPhone（免费 Apple ID 签，每 7 天重签一次）。等有了付费开发者账号，可以用 development 证书签名后手动触发这个 workflow 再验证一次。
- 云端资源还在：项目 `dart-labs-testlab`、服务账号、WIF。不产生费用，安卓的 Test Lab 也能用（Robo 已验证通过）。
