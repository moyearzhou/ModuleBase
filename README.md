# module_base

ZotPaper 公共基础模块，包含网络、存储、日志、主题和通用界面能力。

## 私有 pub 接入

先配置私有仓库 token（在提示中输入，不写进项目）：

```sh
dart pub token add https://pub.zotpaper.cn
```

```yaml
dependencies:
  module_base:
    hosted: https://pub.zotpaper.cn
    version: ^1.1.1
```

内部依赖 `neatly ^0.1.0`、`neatly_telemetry ^0.1.0`、`webdav_client ^1.2.3` 也来自同一私有源，其他公开依赖使用原 hosted 来源，无需给消费方开放这些 Git 仓库。

`1.0.3` 沿用 `v-0.2.3` 的业务行为和资源，并清理发布分析中的未使用代码与冗余判断。包版本独立于 ZotPaper App 版本，Git tag 为 `v-1.0.3`。模块继续保留现有 Flutter module 配置。

## 验证

```sh
flutter pub get
flutter test test/screen_density/live_surfaces_test.dart
flutter pub publish --dry-run
```

发布验证使用已提交文件的干净导出和独立 hosted 消费项目，避免本地 overrides、未跟踪测试或 IDE 文件影响发布。

## 许可

本包按 [内部专有许可](LICENSE) 提供给获授权成员；第三方材料仍遵循其原有许可。

## 国际化（开发分支）

文案使用 `lib/l10n/app_en.arb`、`app_zh.arb` 和 Flutter `gen-l10n`，生成独立的 `ModuleBaseLocalizations` 类型，与宿主、Neatly 的 delegate 分离。宿主统一决定语言：

```dart
import 'package:module_base/res/l10n.dart';
import 'package:neatly/neatly.dart';

MaterialApp(
  locale: selectedLocale,
  supportedLocales: AppLocal.supportedLocales,
  localizationsDelegates: const [
    ...ModuleBaseLocalizations.localizationsDelegates,
    NeatlyLocalizations.delegate,
    // 注册宿主及其他 SDK 自己的 delegate。
  ],
  home: const HomePage(),
);
```

组件通过 `AppLocal.of(context)` 或 `context.moduleBaseL10n`（导入 `ext/l10n.dart`）读取当前宿主文案，不修改全局语言。弹窗和选择面板的默认按钮随语言实时刷新并保留输入；调用方显式传入的文字（包括空字符串）优先，调用方负责翻译标题、内容和业务选项。

旧导入路径 `generated/l10n/l10n*.dart` 及 `AppLocalizations*` 名称继续兼容。旧宿主未注册 ModuleBase delegate 时，组件按宿主 `Localizations.locale` 解析；不支持的语言回退英文，同一语言的地区变体共用语言资源。宿主支持新语言前，应先补齐各 SDK 对应 ARB 并重新生成，不能只修改宿主的 `supportedLocales`。

日期展示建议使用 `date.simple(context: context)`；无界面的格式化可以传 `locale:`。旧的 `l10n`、`AppLocal.syncSystem()` 仅作为无 context 调用的兼容入口，宿主手动切换语言时可用 `AppLocal.setLocale(selectedLocale)` 同步该兼容值；页面组件不依赖这个可变值。

```sh
flutter gen-l10n
flutter test test/l10n/module_base_localizations_test.dart test/screen_density/live_surfaces_test.dart
```

本机开发在当前测试根工程的 `pubspec_overrides.yaml` 指向本地依赖；宿主集成时按需 override 本地 `module_base`、`neatly` 和 `neatly_telemetry`。本地覆盖文件和包含本机路径的 lock 变更不提交；正式发布和验收使用无 override 的干净导出。

`lib/main.dart` 提供中英文切换、计数器、弹窗和选择面板演示；语言切换由演示宿主管理。

## 共用 Telemetry（开发分支）

公共队列、隐私、脱敏和发送实现已迁至独立neatly_telemetry仓库，不再内嵌于ModuleBase。原`utils/telemetry`路径继续导出共享类型，`Telemetry.instance`保留Zotpaper默认Supabase和上下文。

正式包通过`https://pub.zotpaper.cn`消费；开发时在忽略的`pubspec_overrides.yaml`将`neatly_telemetry`指向独立仓库，不能提交本机路径或含override的lock变更。正式消费的lock应将该依赖解析为hosted来源。

## 独立Telemetry SDK

公共核心已迁移至 https://github.com/moyearzhou/neatly_telemetry ，正式包源仍为 https://pub.zotpaper.cn 。ModuleBase保留旧Telemetry/DotTracker/logEvent及默认Supabase包装，核心和厂商映射由独立包维护。新使用方可直接依赖neatly_telemetry，通过SwitchableTelemetrySender选择Supabase、OOS或DualWriteTelemetrySender（OOS主写）。

旧Supabase包装对历史缺失上下文提供兼容回退，完整快照不读取当前账号；事件和日志均写入record_id，目标表需已有对应字段。不会执行DDL。双写的备份是尽力上报，返回值和重试仅以OOS为准，具体语义见独立包README。

本地验证可使用忽略的pubspec_overrides.yaml指向独立SDK；不要提交本机路径或用本地path锁文件代替正式hosted消费。1.1.1依赖共享SDK 0.1.0，发布时先发布SDK，再发布本包。产品宿主云控及策略装配由宿主需求处理。
