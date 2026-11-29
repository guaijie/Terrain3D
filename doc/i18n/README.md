# 本地化类参考文档（检查器悬浮提示）

## 背景

检查器中属性悬浮时显示的注释来自 `doc/doc_classes/*.xml`，这些 XML 由
`SConstruct` 在构建期通过 `GodotCPPDocData` 编译进二进制。

已实测确认：运行时无法翻译这些字符串。`TranslationServer` 与 `.po` 文件
不参与类参考文档的显示（`tr(description)` 原样返回英文）。因此本地化只能
发生在构建期。

## 翻译范围

三类描述文本，都会出现在检查器悬浮提示或帮助面板中：

| 来源 | 例子 | key 格式 |
| --- | --- | --- |
| `<members>/<member>` | 属性描述 | `Terrain3D.vertex_spacing` |
| `<constants>/<constant>` | 枚举值描述 | `Terrain3DCollision.CollisionMode.DISABLED` |
| `<methods>/<method>` | 方法描述 | `Terrain3D.get_intersection()` |

枚举常量是悬浮属性时最容易遗漏的一类：只翻属性不翻枚举值，会看到「属性描述
是中文、下面每个枚举值仍是英文」的半截状态。

## 为什么不直接改英文 XML

本仓库跟踪 Terrain3D 上游。修改既有文件容易在合并时冲突，因此：

* 中文内容全部放在新文件中：`doc/i18n/<locale>/members.json`
* 生成的 XML 也在新目录：`doc/i18n/<locale>/xml/`
* 唯一改动的既有文件是 `SConstruct`（文档 glob 一行）

上游更新英文 XML 后，重新执行 `extract` 只会新增缺失的键，已有的中文译文
保持不变；未翻译的键自动回退英文，不会影响构建。

## 用法

```bash
# 1. 补齐模板（新增上游条目、报告英文已变更的条目）
#    若工作区包含上游没有的 feature 文档，用 --source 指向干净的英文源，
#    避免把未上游化的内容带进翻译
python tools/localize_docs.py extract zh_CN --source /path/to/pristine/doc_classes

# 2. 编辑 doc/i18n/zh_CN/members.json 填入译文

# 3. 生成中文 XML
python tools/localize_docs.py build zh_CN

# 随时查看覆盖率与过期条目
python tools/localize_docs.py status zh_CN

# 4. 用中文文档构建
export TERRAIN3D_DOC_LOCALE=zh_CN     # Windows: $env:TERRAIN3D_DOC_LOCALE='zh_CN'
scons platform=windows target=editor arch=x86_64 -j8
```

不设置 `TERRAIN3D_DOC_LOCALE` 时，构建读取 `doc/doc_classes`，行为与上游一致。

## 翻译约定

保持以下内容原样，不要翻译：

* Godot 标记：`[code skip-lint]`、`[member ...]`、`[method ...]`、`[enum ...]`、
  `[b]`、`[lb]`、`[rb]`、`[url=...]`
* 属性名、类名、函数名、uniform 名（如 `vertex_spacing`、`_light_direction`）
* 引擎 API 名（如 `GeometryInstance3D.layers`）

统一术语：

| 英文 | 中文 |
| --- | --- |
| region | 区域 |
| vertex spacing | 顶点间距 |
| clipmap | clipmap（不译） |
| LOD / Level of Detail | LOD / 细节级别 |
| texel | 纹素（texture element，对应像素 = picture element） |
| albedo | 反照率 |
| roughness | 粗糙度 |
| wetness | 湿润度 |
| instancer | instancer（不译） |
| displacement | 位移 |
| tessellation | 细分 |
| normal map | 法线贴图 |
| ambient occlusion | 环境光遮蔽 |

## 同步上游

`feature/docs-zhcn` 应始终变基到上游最新提交之上，这样既拿到最新代码，
又保留中文翻译：

```bash
git fetch --depth=1 upstream main
git checkout feature/docs-zhcn
git rebase upstream/main
python tools/localize_docs.py extract zh_CN   # 检查是否有英文变更
```

`members.json` 每条记录都保存了翻译时对应的英文原文：

```json
"Terrain3D.vertex_spacing": {
    "source": "The distance between vertices, settable up to 100...",
    "translation": "顶点之间的距离，最大可设为 100..."
}
```

`extract` 会把 `source` 与当前英文比对，列出英文已变更的条目。这样上游修改
描述后不会静默留下一条描述过时行为的译文。`build` 遇到过期条目仍会输出，
只打印警告，不会阻断构建。

## 已知限制

文档在构建期固化，因此同一个二进制内无法在运行时切换语言。中英文需要
构建为两个不同的二进制。
