# c3-lsp-types

[Language Server Protocol](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/)Language Server Protocol (LSP) 3.18 的类型定义与 JSON 编解码，为 **C3 0.8.6** 从官方 metaModel 生成。

对照项目：[`ribru17/gen-lsp-types`](https://github.com/ribru17/gen-lsp-types)（用 LSP 官方 metaModel 生成 Rust `lsp-types` 的项目）。
本项目做同一件事，目标语言换成 C3：同一份 metaModel，产出 C3 类型声明 + 逐类型编解码函数，没有手写维护的类型。

`src/lsp_types.c3`、`src/lsp_codec.c3`、`test/generated_roundtrip_test.c3` 全部由 `tools/generate.py` 生成，
手改会在下次生成时被覆盖。`src/lsp_rpc.c3`、`test/spec_test.c3`、`test/rpc_test.c3`、`test/message_test.c3`、`examples/` 是手写代码。

## 目录

```
c3-lsp-types/
├─ project.json                    # targets: lsp-types (static-lib) / c3_lsp_types (source-lib) / example / uri-demo
├─ manifest.json                   # 库清单：让检出目录本身能当“未压缩库”被依赖（打包时 c3c 不用它，见下文）
├─ src/
│  ├─ lsp_types.c3                 # 类型、常量、枚举、文档注释、blank_*、method 表
│  ├─ lsp_codec.c3                 # to_object / decode_* 编解码，带文档注释与 @require 契约
│  └─ lsp_rpc.c3                   # 手写的 base protocol：帧（Content-Length）、请求 id、三种信封
├─ test/
│  ├─ generated_roundtrip_test.c3   # 439 个生成式往返测试
│  ├─ spec_test.c3                  # 14 个手写行为测试（三态、or 判别、递归、方法表……）
│  ├─ edge_case_test.c3             # 14 个对抗性测试（整数写进 decimal、越界 integer、封闭/开放枚举、UTF-8 帧……）
│  ├─ rpc_test.c3                   # 12 个帧协议测试（含批量拒绝）
│  ├─ json_attr_test.c3             # 5 个 @Json 线名测试（编译期覆盖、键名文本、与 codec 一致）
│  ├─ message_test.c3               # 16 个信封测试（id 类型、result/error 二选一、null id、跨帧往返）
│  ├─ since_attr_test.c3            # 8 个 @Since 反射测试（类型级 / 成员级 / 编译期分支 / 裸版本号）
│  └─ keyword_escape_test.c3         # 生成器产出：保留字转义的真编译检查
├─ examples/
│  ├─ initialize_demo.c3            # 可运行 demo：帧 → 解码 → 构造 → 编码
│  └─ uri_document_table.c3         # 可运行 demo：文档表 + didChange + publishDiagnostics
├─ .github/
│  ├─ actions/setup-c3c/action.yml  # 装并缓存 pin 住的 c3c（v0.8.6）
│  └─ workflows/gate.yml            # CI：九步闸门 ×2 OS + 12 条变异
│     workflows/release.yml         # tag → 闸门 → 版本三处核对 → 发布 .c3l
└─ tools/
   ├─ generate.py                   # 生成器（纯 python 标准库，无第三方依赖；只有这一份）
   ├─ gate.py / gate.nu             # 九步发布闸门：远端 Python / 本地 Nu，同一份清单
   ├─ audit.py / audit.nu           # 结构审计：生成结果 vs metaModel 逐字段比对
   ├─ verify_contracts.py / .nu     # 契约证明：合法值通过、越界值 abort
   ├─ check_package.py / .nu        # 打包闸门：manifest.json 与 .c3l 条目逐项核对
   ├─ mutate_nu.ps1                 # 12 条反向变异；加 -Py 改跑 Python 那份审计
   ├─ bench_py.py / bench_nu.nu     # 同一套三段基准，用于比较两种实现的代价
   └─ metaModel.json                # LSP 3.18.0 metaModel（435 KB）
```

## 构建与测试

需要 c3c ≥ 0.8.6：代码按 0.8.6 的语言版本写，0.8.6 与 0.8.7（LLVM 23.1.6）上都跑过全套闸门；CI 跟最近一次 release，不锁版本。

```bash
# 一条命令跑完全部九步：本地用 Nu，远端 / CI 用 Python，同一份清单、同一套判定
nu tools/gate.nu                  # audit → 两个库 → 打包闸门 → c3c test → 两个 demo → 契约 → docgen
python tools/gate.py              # 远端那份；--c3c PATH 指定编译器

c3c build lsp-types               # out/lsp-types.lib + out/headers/
c3c build c3_lsp_types            # out/c3_lsp_types.c3l（source-lib，分发用）
c3c test                          # 收集所有 @test 并运行：510 passed, 0 failed
c3c build example && ./out/example.exe
c3c build uri-demo && ./out/uri-demo.exe
c3c docgen                        # 文档自检：解析全部 <* ... *>，产出 docs.html
python tools/audit.py             # 单跑审计：387 结构 / 1095 个 @Json 线名 / 40 枚举 / 95 方法 / 4 信封 / 文档格式 / @since/@Since，0 差异
python tools/verify_contracts.py  # 单跑契约：2^31-1 通过，3e9 abort（--c3c PATH 指定编译器）
python tools/check_package.py     # 单跑打包闸门：manifest.json 字段 + .c3l 条目集合核对
nu tools/audit.nu                 # 同一份审计的 Nu 实现（见"两套工具链"）
nu tools/bench_nu.nu              # 对照 python tools/bench_py.py
```

当前状态（可复现）：

```
510 tests run.
Test Result: PASSED: 510 passed, 0 failed, 0 skipped.

codec functions documented: 1054
unions with integer arms guarded: 10
@since annotations: 588 (203 declaration tags, 183 member tags, 186 codec docs on versioned structs)
envelope builders checked: 4; envelope types in generated code: 0
structures checked: 387/387
@Json wire keys: 1095 members, 527 codecs cross-checked
enumerations checked: 40
closed enum decode sites range-checked: 47; open integer sets left open: 3
methods: 69 requests + 26 notifications = 95, table arms 95
problems: 0

contracts verified: 2^31-1 encodes, 3e9 aborts on the @require

manifest.json: provides=c3_lsp_types version=0.5.2 langrev=1 sources=['src/**']
archive: 6 entries (LICENSE, README.md, manifest.json, src/lsp_codec.c3, src/lsp_rpc.c3, src/lsp_types.c3)
archive manifest: provides=c3_lsp_types version=0.5.2 sources=['src/**']
problems: 0
```

上述命令全部 0 error、0 warning。

`out/example.exe` 的真实输出：

```
framed 117 bytes of payload
initialize is a request: params InitializeParams -> result InitializeResult
client pid = 4242
root uri = file:///work
result = {"capabilities":{"hoverProvider":true,"positionEncoding":"utf-8"},"serverInfo":{"name":"c3-lsp-types","version":"0.5.2"}}
reply = 178 bytes, jsonrpc 2.0, id echoed
```

## 用法

```c3
import lsp_types;
import lsp_rpc;
import std::collections::maybe;
import std::collections::object;
import std::encoding::json;

// 1) base protocol：文本 -> 帧
lsp_rpc::Frame frame = lsp_rpc::first_frame(wire)!!;

// 2) 帧体 -> DOM -> 强类型（解码是自由函数：fn T? decode_<snake>(Allocator, Object*)）
Object* message = json::parse(tmem, frame.body)!!;
Object* params_json = message.get("params")!!;
InitializeParams params = lsp_types::decode_initialize_params(tmem, params_json)!!;

if (params.process_id.kind == InitializeParamsProcessIdKind.INTEGER)
{
    io::printfn("client pid = %d", params.process_id.integer);
}
String root = params.root_uri.kind == InitializeParamsRootUriKind.DOCUMENT_URI
    ? params.root_uri.document_uri
    : "(none)";

// 3) 可选字段：非抛错的 get() 返回 Maybe，不关心 Optional 时用 has_value()
maybe::Maybe{String} locale = params.locale.get();
if (locale.has_value) io::printfn("locale = %s", locale.value);

// 4) 强类型 -> DOM -> 文本（编码是方法：fn Object* T.to_object(&self, Allocator)）
InitializeResult result = lsp_types::blank_initialize_result(tmem);   // 必需字段全部填好的最小实例
result.capabilities.position_encoding.set(lsp_types::POSITION_ENCODING_KIND_UTF8);
String response = json::marshal_try(tmem, result.to_object(tmem))!!;
```

`examples/initialize_demo.c3` 就是这段的完整可运行版本，`c3c build example` 会编译它。

### 作为依赖使用（写自己的语言服务器）

包名是 `c3_lsp_types`，模块名是 `lsp_types`：target 名只能用小写字母、数字和下划线（`c3c` 拒绝 `c3-lsp-types` 这种带连字符的名字），
而模块名取自源码里的 `module` 声明，与包名无关。

**方式一：打包后引用（分发用）**

```bash
c3c build c3_lsp_types        # -> out/c3_lsp_types.c3l（约 240 KB）
```

```json
{
  "dependency-search-paths": ["../c3-lsp-types/out"],
  "dependencies": ["c3_lsp_types"]
}
```

包内只有 6 个条目：`manifest.json`、`LICENSE`、`README.md` 和 `src/` 下三个 `.c3`。测试不打包，
所以使用方不会被 218 KB 的往返测试连累。

**方式二：直接把检出目录当库（联调用，不打包）**

仓库根的 `manifest.json` 就是干这个用的。`c3c` 只在搜索路径下找 `*.c3l`（文件或目录），
目录名随意、后缀必须是 `.c3l`，包名认的是 `manifest.json` 里的 `provides`：

```powershell
# Windows：把检出目录挂成一个名为 c3_lsp_types.c3l 的目录
cmd /c mklink /J ..\lib\c3_lsp_types.c3l C:\path\to\c3-lsp-types
```

```json
{
  "dependency-search-paths": ["../lib"],
  "dependencies": ["c3_lsp_types"]
}
```

`linux/macOS` 用 `ln -s` 等价，或者干脆把仓库拷成 `<任意名>.c3l` 目录。改完源码不必重新打包，
`c3c run` 立刻生效——这也是本仓库自己验证 `manifest.json` 的方式：

```
encoded = {"line":7,"character":3}
decoded = 7:3
```

写代码时两个必须知道的点：所有 `src/*.c3` 都是 `module lsp_types`（`lsp_codec.c3` 也是），所以只有 `import lsp_types;` 一个模块；
`import` 之后跨模块调用仍要写前缀，`lsp_types::blank_position(mem)`。

### 包清单：`manifest.json` 到底谁在读

同一个名字有两个文件，职责完全不同，实测结论如下：

- **`.c3l` 里的那份由 `c3c` 生成**。每次 `build c3_lsp_types` 都重写，项目根的 `manifest.json` 在打包时被**忽略**
  （实测：根文件写 `sources: ["src/**"]`，产物里依旧是编译器自己算的那份）。
- **项目根的那份只服务“方式二”**。删掉它，消费端立刻失败：`Could not open file "…/c3_lsp_types.c3l/manifest.json"`。
- **产物 manifest 的 `sources` = 全局 `sources` + target 的 `sources`，且不去重**。target 里写 `sources` 会得到
  `["src/**", "src/**", "test/**"]`，八个测试文件全进包（14 条目）；改成 `sources-override` 才是干净的 `["src/**"]`（6 条目）。
  这就是 `project.json` 里 `c3_lsp_types` 用 `sources-override` 而不是 `sources` 的原因。
- **两份描述符必须一致**：`provides` / `version` / `authors` / `langrev` / `sources`。版本号要手抄两处
  （`project.json`、`manifest.json`），`python tools/check_package.py` 负责在漂移时报错。

`tools/check_package.py` 逐项核对上面四条，三种故意破坏都能拦住（反向验证过）：

```
FAIL: project.json: c3_lsp_types uses 'sources'; c3c appends it to the global sources, so test/** would be packaged.
FAIL: archive: unexpected entries ['test/edge_case_test.c3', ...]
FAIL: manifest.json: version '0.5.1' != project.json '0.5.2'
```

### 一条最小服务端闭环：文档表 + 诊断

`examples/uri_document_table.c3`（`c3c build uri-demo && ./out/uri-demo.exe`）把 URI 别名放进真实回路：
帧 → `didOpen` 解码 → `HashMap{DocumentUri, TextDocumentItem}` → `didChange` 全量同步 →
组 `publishDiagnostics` → 重新编码成帧。

因为 `alias` 是透明的，整条链路上没有一次 URI 转换：`uri.starts_with("file:///")`、`uri[8..]`、
`docs.get_ref("file:///work/a.c3")` 都是直接在 `String` 上做。

```
textDocument/didOpen
  open work/a.c3 (c3) v1, 34 bytes
  <- 1 diagnostics, 336-byte frame
     {"diagnostics":[{"severity":4,"range":{"start":{"line":1,"character":3},"end":{"line":1,"character":7}},"message":{"value":"**TODO** left in the buffer.","kind":"markdown"},"source":"uri-document-table"}],"uri":"file:///work/a.c3","version":1}
textDocument/didChange
  changed work/a.c3 -> v2
  <- 0 diagnostics, 149-byte frame
     {"diagnostics":[],"uri":"file:///work/a.c3","version":2}
textDocument/didOpen
  rejected untitled:Untitled-1: not a file: URI
table holds file:///work/a.c3 v2
```

这个例子踩到的四个点，写 server 时都会遇到：

| 现象 | 原因 | 写法 |
| --- | --- | --- |
| `Diagnostic.message` 不能直接赋 `String` | metaModel 里是 `string \| MarkupContent`，生成成带 `kind` 的包装结构体 | 先 `.kind = DiagnosticMessageKind.MARKUP_CONTENT`，再填对应成员 |
| `severity` / `source` / `version` 进不了结构体字面量 | 可选成员是 `Field{T}` | 先建字面量，再 `d.severity.set(...)` |
| `docs.get(...)` 不能当 `bool` | 返回 `T?`，不是 `T` | `?? null` 或 `@ok(...)`；要就地改文档用 `get_ref` |
| 返回 `Diagnostic[] one = { d };` 后读到全 0 或垃圾 | C3 的数组字面量是**栈**数组，函数返回即失效 | `mem::new_array(Diagnostic, 1)` 显式分配到堆 |

最后一条不是本库的约束，是 C3 语义；但解码出来的值动辄是几百字节的结构体，
拿栈数组当返回值很容易只在小输入下"看起来对"。

### 方法表：字符串 -> 类型化调度

metaModel 的方法条目生成成常量表，运行期用字符串 switch 查（不是线性扫 map）：

```c3
MethodKind kind = lsp_types::method_kind("textDocument/hover");   // 未知方法 -> MethodKind.UNKNOWN
MethodInfo info = lsp_types::method_info(kind);                   // 指定初始化器，结构体字面量
// info.name        -> "textDocument/hover"
// info.is_request  -> true
// info.params_type -> "HoverParams"
// info.result_type -> "HoverResult"
```

`method_info` 是 `switch` + 指定初始化器 `{ .kind = ..., .name = ... }` 直接返回，没有中间表分配。

### 可选字段：`undefined` / `null` / 有值

LSP 的 JSON Schema 里这三者语义不同（gen-lsp-types 用 `Option<Option<T>>`）。C3 这边是泛型结构体 + 方法族：

```c3
struct Field <Type>
{
    bool present;  // JSON 里出现过这个键
    bool is_null;  // 出现且值为 null
    Type value;
}

fn bool Field.has_value(&self)                 // present && !is_null
fn void Field.set(&self, Type value)           // 置值
fn void Field.set_null(&self)                  // 显式 null
fn void Field.clear(&self)                     // 回到 undefined
fn Type Field.or(&self, Type fallback)         // 有值取之，否则 fallback
fn maybe::Maybe{Type} Field.get(&self)         // 无值不抛错，返回空 Maybe
```

编码时 `present == false` 不写键；`present && is_null` 写 `null`；否则写值。`Field` 的方法是泛型结构体方法，
`Type` 在方法体内直接可用，不需要额外参数化。

**例外**：metaModel 里本身就允许 `null` 的**必填**字段（如 `processId: integer | null`、`rootUri: DocumentUri | null`）
不是 `Field`，而是 or 类型，用 `kind == ...Kind.NONE` 表示 `null`，编码时输出 `null`。

### 联合类型（metaModel 的 `or`）

匿名 `or` 无 tag，生成成"结构体 + tag 枚举 + 每个变体一个字段"，字段行内注释标出对应的 tag：

```c3
enum TextDocumentContentChangeEventKind : char
{
    NONE,
    TEXT_DOCUMENT_CONTENT_CHANGE_PARTIAL,
    TEXT_DOCUMENT_CONTENT_CHANGE_WHOLE_DOCUMENT,
}

struct TextDocumentContentChangeEvent
{
    TextDocumentContentChangeEventKind kind;
    TextDocumentContentChangePartial text_document_content_change_partial;  // TEXT_DOCUMENT_CONTENT_CHANGE_PARTIAL
    TextDocumentContentChangeWholeDocument text_document_content_change_whole_document;  // TEXT_DOCUMENT_CONTENT_CHANGE_WHOLE_DOCUMENT
}
```

解码时按"必需键数量降序"试探变体：先把要求最严（必填键最多）的变体试一遍，避免 `TextDocumentContentChangeEvent`
这类"窄变体先命中、宽变体永远不可达"的错判。排序是稳定的，同分变体保持 metaModel 里的原始顺序。
`NONE` 表示 `null`（仅当该 or 类型本来允许 `null`）。

### 枚举

- **整数枚举** → C3 `constset`：`DiagnosticSeverity { ERROR = 1, WARNING = 2, ... }`，编码成 JSON 整数。
  赋值给 `Object` 时不能直接把 `constset` 写进去，要先落到整型临时变量
  （`long tmp = (long)sev; target = tmp;`），生成器已处理。

  每个整数枚举旁边生成一个判值函数，解码时用它决定"未声明的值"的命运：

  ```c3
  fn bool text_document_sync_kind_is_declared(long v) @inline
  {
  	return v == 0 || v == 1 || v == 2;
  }
  ```

  - **开放集合**（metaModel 标 `supportsCustomValues` 的 3 个：`ErrorCodes`、`LSPErrorCodes`、`WatchKind`）：
    未声明的值原样保留。`FileSystemWatcher.kind = 8` 能解出来，也能原样编回去——对端只是用了本版本没听过的位。
  - **封闭集合**（其余 22 个）：未声明的值是协议违例，解码返回 `DECODE_ERROR`。`DiagnosticSeverity: 99`
    不会变成一个含义不明的数字，也不会被当成合法严重级别传给上层。
- **字符串枚举** → `alias X = String` + 逐值常量（`SEMANTIC_TOKEN_TYPES_NAMESPACE = "namespace"`）。
  LSP 里字符串枚举是开放集合，用 `String` 不丢信息，常量只是方便书写。

### 空白构造函数

每个类型都有一个自由函数 `blank_<snake>(Allocator)`，返回"必需字段全部填好、可选字段全部 undefined"的最小合法实例：

```c3
Diagnostic d = lsp_types::blank_diagnostic(tmem);   // range、message 已填好，severity 仍是 undefined
assert(!d.severity.present);
```

规则：`map` 字段 `.init(a)`、必需 `constset` 取第一个成员、必需 stringLiteral 取该字面量、必需 struct / or / tuple
递归 `blank_*`、或类型按"必需键最少"的变体取（保证空白实例至少能编码出去，而不必伪造一堆必填键）。
生成器为 527 个类型各产出一个 `blank_*`。

> 为什么不写成方法：C3 要求方法的第一个参数是自身类型，`fn T T.blank(Allocator)` 会被拒绝
> （"The first parameter of a method must be of type T"），所以是自由函数。

### 复杂 JSON

- `LSPAny` / `LSPObject` / `LSPArray` → `Object*`（直接借 `std::collections::object` 的 DOM，规避递归类型实例化）。
  编码时 `null` 指针会先补成 JSON `null` 节点，不会漏出空指针。
- `map<...>` → `std::collections::map` 的 `map::HashMap{Key, Value}`。
- 数组 → `T[]` slice；`tuple` → `Item0` / `Item1` 结构体（JSON 里仍是定长数组，解码要求元素数足够）。
- `DocumentUri` / `URI` / `RegExp` → `alias ... = String`。
- 空对象 `literal` → 带 `char _reserved;` 的空结构体（C3 不允许零长结构体）。
- 唯一的递归类型 `SelectionRange.parent` 生成成 `Field{SelectionRange*}`，按指针编解码。

### 文档注释

metaModel 的 `documentation` 会写成 C3 文档注释 `<* ... *>`（结构体、联合、字面量级）。字段不单独挂文档——C3 的
`@param` 只能在函数/宏上用于契约，写在结构体上会报 `Contracts can only be used with generic declarations and modules`，
所以字段说明并进结构体文档的正文（`Frame` 就是这样描述的）。

生成时做了三件事：

- **正文消毒**：`<*` / `*>` / `*/` 会被转义，避免文档内容提前闭合注释块。
- **`@since` 变成自定义注解**：metaModel 的版本标记原样保留为 `@since "3.16.0"`（自定义注解必须带字符串参数，
  不带引号会报 `Expected a string description for the custom contract '@since'`）。它被编译器静默忽略，`c3c docgen`
  也不收录，纯粹是给读源码的人看的版本线索。
- **注解排在正文之后**：C3 要求自由文本全部位于注解之前，所以 `@since` 一律从正文里抽出来、按出现顺序去重后放到块尾；
  版本号后面若跟了说明（如 `3.18.0 ServerInfo type name added.`），版本进注解、说明改写为正文的 `Since 3.18.0: ...`。
  句中出现的版本（`is deprecated @since 3.16.0.`）不是注解，改写成 `is deprecated (since 3.16.0)`。

字段与枚举成员只有 `//` 注释，版本信息写成 `Since 3.16.0: ...`，不冒充注解。`tools/audit.py` 会核查：每个 metaModel
声明了 `since` 的类型（含 `constset`、字符串枚举、被展平成 `struct + Kind` 的联合）都有对应注解，两个编解码函数的
文档块也各带一份，且全文没有未加引号或夹在正文里的 `@since`。

### 标识符与保留字

LSP 的属性名是 camelCase，C3 成员是 snake_case，生成时统一映射（`newText` → `new_text`、`textDocument` → `text_document`）；
JSON 侧永远写原始键名（`_o.set("textDocument", ...)`），只有 C3 标识符变。

保留字表按语言手册 §11_1_1 逐字录入 C3 **0.8.6**：67 个 = 24 个内置类型名 + 43 个声明/语句关键字。
命中就加尾下划线（`static` → `static_`），数字开头加前导下划线（`2d` → `_2d`）。旧表有两类错：

- **7 个假关键字**：`self` / `new` / `trap` / `unreachable` / `typeof` / `distinct` / `operator` 在 0.8.6 里都不是保留字
  （`new` 是 stdlib 的分配函数，`@operator` 才是属性名）。旧表把它们也转义，会把合法字段名错写成 `self_`、`new_`。
- **漏了 13 个真关键字**：`asm` / `attrmacro` / `extern` / `static` / `tlocal` / `lengthof` / `foreach_r` /
  `bfloat` / `float16` / `float128` / `int128` / `uint128` / `untypedlist`。漏一个就意味着某个 LSP 属性一旦叫这个名字，
  生成出来的成员名编译不过。

验证是双重的：

- `python tools/generate.py --self-test`：表级检查——67 个必须被转义、7 个必须原样、抽样属性映射正确，并带
  `len(C3_KEYWORDS) == 67` 的断言防止改表时手滑。
- `test/keyword_escape_test.c3`（生成器产出）：把 67 个转义名和 7 个原名**真的声明成 C3 成员并赋值**，
  表一旦漂移，`c3c test` 直接编译失败。这是编译器给的证据，不是字符串比对。

当前 metaModel 的 389 个属性名与保留字没有交集，所以这次修正不改变生成产物的任何内容——它修的是"换一份 metaModel 就会炸"的隐患。

### 成员的 JSON 键：`@Json`

每个属性成员都带着自己在线上的键名：

```c3
struct Position
{
	uint line @Json("line");
	uint character @Json("character");
}
```

`@Json` 是库自己声明的属性宏，落成标准 `@tag`：

```c3
attrmacro @Json(key) = @tag("json", key);
```

于是键名成了**编译期数据**，可以用反射读，不必在别处重复写一遍字符串：

```c3
String k = $reflect(Position.character).get_tag("json");   // "character"

// 或者遍历整个结构体
$foreach $m : Position::members:
    io::printfn("%s -> %s", $m.name, $m.get_tag("json"));
$endforeach
```

几个设计取舍：

- **不复用 `std::encoding::json` 的注解.** 0.8.6 的 `std::encoding::json` 完全按 `$member.name` 取键
  （`json_marshal.c3` 里键名只来自成员名），没有任何重命名或字段注解机制可对接；把本库类型直接喂给它，
  `Field{T}` 会变成 `{"present":false,"is_null":false,"value":{...}}`，联合类型会把所有变体连同深层嵌套全 dump 出来。
  所以键名注解只能是我们自己的层，由本库的 codec 消费。
- **键名必须独立存在.** LSP 的键是 camelCase（`processId`），C3 成员是 snake_case（`process_id`），两者永久不同名，
  没有从成员名推导键名的捷径。
- **覆盖范围.** 1095 个属性全部带注解，注解文本与 metaModel 的属性名逐字相同；137 个"联合包装"
  （`DocumentFilter`、`GlobPattern` 这类 `struct + ...Kind`）的成员**不带**注解——包装结构自己没有 JSON 对象，
  它直接写成活动变体的对象，没有属于自己的键。
- **两条独立的事实互相校对.** `tools/audit.py` 同时读成员注解与 `to_object` 里 `_o.set("...")` 的字面量，
  要求集合与顺序都一致，还要与 metaModel 的属性名一致。把 `Position.line` 的注解改成 `lines` 试一次，
  会同时报 `Position.line: wire key 'lines' != metaModel 'line'` 和 `Position: codec keys [...] != annotated keys [...]`。
- **工具面.** `c3c docgen --json` 把 `@Json` 收在模块的 `attrdefs` 里（成员级属性不进 docgen 输出，
  读具体键名要靠反射）；`test/json_attr_test.c3` 用编译期 `$error` 证明"每个属性都有非空注解"，
  并用运行时断言证明 codec 写的正是这些键。

### 版本：`@Since`

metaModel 给类型和属性都标了"哪个协议版本引入的"。注解管文档、tag 管代码，两者都写，`tools/audit.py` 强制它们与 metaModel 三方一致：

```c3
<*
 Represents programming constructs like functions or constructors in the context
 of call hierarchy.

 @since "3.16.0"
*>
struct CallHierarchyItem @Since("3.16.0")
{
	...
	// Since 3.17.0
	Field{String} collapsed_text @Json("collapsedText") @Since("3.17.0");
}

attrmacro @Since(version) = @tag("since", version);
```

读法（两处都是编译期常量，没有运行开销）：

```c3
$if CallHierarchyItem.has_tag("since"):                    // 类型级：T::has_tag / T::get_tag
    String v = (String)CallHierarchyItem::get_tag("since");// "3.16.0"
$endif

$if $reflect(FoldingRange.collapsed_text).has_tag("since"):
    String m = (String)$reflect(FoldingRange.collapsed_text).get_tag("since");  // "3.17.0"
$endif
```

**为什么写两份**：`@since "3.16.0"` 是文档注解，编译器丢掉它，只有 docgen 渲染；`@Since("3.16.0")` 落成
`@tag("since", "3.16.0")`，反射能读，但 docgen 不输出成员属性（实测：`docgen --json` 里 `types[].members[]`
只有 `name` / `type`，`attrdefs` 只列属性宏本身，不列每个成员的 tag）。

**能挂 tag 的位置是实测出来的**，0.8.6 的行为和直觉不同：

| 声明 | 位置 | 说明 |
| --- | --- | --- |
| struct / 联合包装 | `struct X @Since("v")` | 写进 `<* ... *>` **不生效**：编译器接受这行、静默丢弃，读出来是"没有 tag" |
| enum / constset | `enum X @Since("v")` / `constset X @Since("v")` | 同上，必须写在声明行 |
| 成员 | 声明行，跟在 `@Json` 之后 | 未挂 tag 时直接 `get_tag` 编译报错（`always check with '.has_tag(...)'`），须先 `has_tag` |
| alias | —— | `@tag` 不是合法 alias 属性（`'@tag' is not a valid alias attribute`），13 个带版本的别名只留注解 |

数量：**203 个声明带 tag**（192 个 struct + 11 个整数枚举）、**183 个成员带 tag**、13 个带版本的 alias 只有注解；
588 处 `@since` 注解的其余部分分布在 1054 个 codec 函数文档里——函数不加 tag，它编码的类型的版本已经写在该类型上，
没有读者。

三个刻意的取舍：

- **只给 metaModel 的 `since` 打 tag。** `ServerInfo` 的实体 `since` 是 `"3.18.0 ServerInfo type name added."`，
  正文里另有一行 3.15.0；同名 tag 只能有一个值，所以正文里的版本留在注解中。
- **版本先规范化。** metaModel 有四种写法：`"3.16.0"`、`"3.16.0."`、`"version 3.12.0"`、`"3.17.0 - support for ..."`。
  生成器和审计共用同一个 `split_since()`，tag 里永远只有版本号——带句点或带说明的 tag 永远匹配不上协商版本。
- **成员保留散文行。** docgen 不显示成员属性，所以成员的版本另写成上一行注释 `// Since 3.17.0`；审计要求它等于
  tag、等于 metaModel。`WorkspaceClientCapabilities.fileOperations` 这类只在正文写 "Since 3.16.0"、没有
  `since` 字段的属性，审计只允许出现 metaModel 亲口说过的版本，凭空加版本会报错。

`test/since_attr_test.c3` 用 8 个测试覆盖：类型级 tag、constset tag、无版本类型确实"没有 tag"、成员 tag、
可选包装（`Field{T}`）成员 tag、联合包装 tag、编译期 `$if` 分支、以及"每个 tag 都是裸版本号（带点、无空格）"。

### 错误处理

解码器返回 `T?`，失败时抛出 `DECODE_ERROR` / `MISSING_FIELD` / `TYPE_MISMATCH`（定义在 `lsp_types.c3` 的 `faultdef`）：

```c3
InitializeParams? p = lsp_types::decode_initialize_params(tmem, o);
if (catch err = p)
{
    io::printfn("bad initialize params: %s", err);
}
```

`!!` 是"失败即 panic"，示例里为简短用了它；正式服务端请走 `catch` 分支。

### 文档注释与契约

生成的每个函数都带 `<* ... *>` 文档块（1054 个：527 个 `to_object`、527 个 `decode_*`），不是模板化的一句话：

```c3
<*
 Decode a `Position` from a JSON object, rejecting values the LSP schema forbids.

 @param a : "allocator that owns any data referenced by the result"
 @param _o : "the JSON value; it must be an object"
 @return "the decoded value"
 @return? DECODE_ERROR, MISSING_FIELD, TYPE_MISMATCH : "the first violation found"
*>
fn Position? decode_position(Allocator a, Object* _o)
```

格式按 0.8.6 手册 §5_8_1 和标准库的写法来，五条硬规则（`tools/audit.py` 会逐条核查）：

1. **只有一种文档形式**：`<* ... *>`。`//!` 和 `///` 在 C3 里只是普通注释，`c3c docgen` 不会收录。
2. **`@param` 必须带冒号**：`@param a : "..."`，漏冒号报 `Expected a ':' before the description`。
3. **描述用双引号**：`` `...` `` 在文档里是行内代码标记，写进 `@param` 描述会把整句渲染成等宽代码；标准库 1584 处 `@param` 里
   绝大多数用 `"..."`。
4. **`@return` 与 `@return?` 分工**：`@return` 描述返回值，`@return?` 只列 fault。只用 `@return?` 时 `c3c docgen --json` 的
   `docs` 里**不会出现 return 字段**（实测），所以 527 个 `decode_*` 都补了 `@return`。
5. **注解全部排在正文之后**：`@param` / `@require` / `@return` / `@return?` / `@since` 依次成块，正文再往后写任何文字都会报
   `Expected a directive starting with '@' here`。

顺手清掉的另外三处：结构体文档里残留的 `<summary>` / `<param name="...">` XML 式标签（那是 Doxygen 语法，C3 不认，
会原样出现在生成的文档里）、`Field{T}` 的方法族之前完全没有文档、`lsp_rpc.c3` 顶部用 `//!` 写的模块说明。

现在 `c3c docgen --json` 的产物里 `<summary>` 出现 0 次、注解描述里的反引号 0 次，1066 个函数中只有 `void write_header`
没有 `@return`（返回 void，本就不该有）。

`to_object` 说明"哪些键不会出现"，`blank_*` 说明"必需填满、可选留空"，联合类型的编解码说明变体判别顺序。

**契约只约束调用方的责任，不约束不可信输入**：

- **编码侧**（`to_object`）用 `@require` 把整数成员钉在规范区间，共 38 条：18 个 `uinteger` 标量字段、6 个 `integer` 标量字段、
  3 个 `uinteger[]`（`SemanticTokens*` 家族）、11 个联合变体（`DiagnosticCode`、`ProgressToken`、`CancelParams.id` 这类）。
  数组没法写成单条表达式，走 `all_uintegers(uint[])` / `all_integers(long[])` 两个辅助函数。
- **解码侧一条契约都没有**：客户端发来的坏数据必须是 fault，不能 abort 进程。这条边界是刻意的，不是漏写。

契约在 safe / debug 构建里编成 `assert`（`c3c` 默认行为），`--safe=no` 时被编译掉，只留作优化提示。

`tools/verify_contracts.py` 证明它真的会响：现场编译两个小程序，合法的 `2147483647` 打印 `legal ok` 并退出 0；`3000000000` 触发

```
ERROR: '@require "self.line <= 2147483647" violated: 'LSP uinteger is 0 .. 2^31-1'.'
```

并以非零码退出。这是编译器给的证据，不是注释里的承诺。

### 解码边界：JSON 只有一种数字

`metaModel` 区分 `integer` / `uinteger` / `decimal`，JSON 不区分。生成器按"接受合法写法、拒绝错误写法"处理这三类：

| LSP 类型 | C3 类型 | 接受 | 拒绝 |
| --- | --- | --- | --- |
| `integer` | `long` | `-2147483648 … 2147483647` 的整数 | 越界、浮点（`1.5`）、字符串、`null` |
| `uinteger` | `uint` | `0 … 2147483647` 的整数 | 负数、`> 2^31-1`、浮点 |
| `decimal` | `double` | 整数或浮点（`1` 与 `1.0` 都行） | 字符串、布尔 |

区间按规范原文取：`integer` = signed 32-bit，`uinteger` = `0` 到 `2^31-1`。注意 `uinteger` 的上界**不是** `uint`
的容量 `2^32-1`——C3 的 `uint` 装得下，但规范不允许，所以按规范卡。

前两条不是理论问题，是这一轮跑出来的真缺陷：

- `decimal` 原先直接用 `Object.to_value(double)`，而该函数 strict 模式只认浮点。VS Code 发 `Color` 时写的是
  `{"red":1,"green":0,"blue":0,"alpha":0.6}`，`1` 是整数 → `TYPE_MISMATCH`，`DocumentColor` 整个解不出来。
- `uinteger` 原先直接 `Object.to_value(uint)`，而它内部只是 `is_int()` 后强转，**不做范围检查**：
  `-1` 静默回绕成 `4294967295`，`4294967296` 截断成 `0`。位置信息错得毫无声响，比直接报错更糟。

现在 `uinteger` 走 `long` 中转 + 显式区间判断，`decimal` 走"整数/浮点分流"。`integer` 也一并按规范卡到
signed 32-bit；`uinteger` 的上界从最初的 `2^32-1`（`uint` 的容量）收紧到 `2^31-1`（规范的 `uinteger`）。
三处都有测试固定：`test/edge_case_test.c3` 里的 `test_decimal_accepts_integer_json`、
`test_uinteger_rejects_negative`、`test_uinteger_rejects_overflow`、`test_integer_range`
（前三条在修复前是红的，最后一条在收紧区间前是绿的——`2^31` 曾经能通过）。

其余边界同样有断言：必需字段写 `null` → `DECODE_ERROR`；可选字段写 `null` → `present && is_null`，编码回 `null`；
未知枚举值（`severity: 99`）原样保留而不是归零；`Content-Length` 必须按 **UTF-8 字节数**计，按字符数计的帧
截出来的体解析不过。

## 帧协议（`src/lsp_rpc.c3`）

`lsp_types` 只描述负载，`lsp_rpc` 负责 `Content-Length` 分帧：

```c3
String wire = lsp_rpc::encode(tmem, body);                     // "Content-Length: N\r\n\r\n" + body
String typed = lsp_rpc::encode_typed(tmem, body, lsp_rpc::JSONRPC_MEDIA_TYPE);

usz cursor = 0;
lsp_rpc::Frame? f = lsp_rpc::next_frame(buffer, &cursor);
switch (catch err = f) { ... }
```

- 流式语义：缓冲区不完整不是错误，返回 `faultdef NEED_MORE_DATA`，调用方补数据后重试，游标不动。
- 头名大小写不敏感（`content-length` 合法），未知头被忽略，缺 `Content-Length` → `MISSING_LENGTH`，
  非数字或负数 → `BAD_LENGTH`，没有冒号的行 → `MALFORMED_HEADER`。
- `Content-Type` 缺省时，`Frame.content_type` 报协议默认值 `application/vscode-jsonrpc; charset=utf-8`，
  不是空串——规范规定对端必须按这个默认值理解。
- 长度先比后加（`content_length > buf.len - body_at`），`Content-Length` 报到 `usize.max` 也不会整数回绕成"完整帧"。
- 切片一律用"起点 + 长度"形式（`buf[start : len]`），避免 C3 里 `..` 是闭区间导致的越界。
- **批量被按名字拒绝**：base protocol 写明不支持 JSON-RPC batch，所以 `is_batch_body(body)` 只看首个非空白字节是否为 `[`，
  `single_message(tmem, body)` 对数组体抛 `BATCH_NOT_SUPPORTED`。没有这层守卫的话，一个 batch 体会一路走到某个解码器，
  最后报成 `TYPE_MISMATCH`——结果虽对，但对端看到的是"字段类型错了"，而不是"你不该批量发"。

## 消息信封与请求 id（`lsp_rpc`）

信封属于 JSON-RPC 2.0，不属于 metaModel：`metaModel.json` 里没有 `RequestMessage` / `ResponseMessage` /
`ResponseError` / `NotificationMessage`，`jsonrpc` 这个成员名在生成的 `lsp_types.c3` 里出现 **0 次**。
所以信封不进生成文件（`tools/audit.py` 把它当错误报），而是手写在 `lsp_rpc` 里，只用 `Object*` DOM，
不依赖 `lsp_types` 的任何一个类型。服务端完全可以自己拼信封——前提是自己扛住下面五条，它们没有一条能靠"写得小心"长期保证：

| 不变量 | 破坏之后对端看到什么 |
| --- | --- |
| 成功的响应**必须**带 `result`，没有返回值时写 `null` 而不是省略 | 部分客户端把缺字段当解析错误，直接丢弃响应 |
| `result` 与 `error` 恰好一个 | 两个都在，行为未定义 |
| `id` 必须按原 JSON 类型回显（`1` 仍是数字，`"1"` 仍是字符串） | id 匹配不上，请求永远挂着 |
| 请求带 `id`，通知不带 | 通知带 id 会被当成请求，对端等你回包 |
| 无法确定 `id` 时（parse error / invalid request）响应写 `"id": null` | 用 `0` 或 `""` 冒充，会误配到真实请求 |

因此这里给的不是"一套信封类型"，而是四个构造器 + 一个带 tag 的 id：

```c3
lsp_rpc::RequestId id = lsp_rpc::id_of_int(7);             // 或 id_of_string("7")、id_unknown()
Object* ok   = lsp_rpc::response_message(tmem, id, result); // result 为 null 时写 "result": null
Object* ko   = lsp_rpc::error_message(tmem, id,
                 (long)lsp_types::LSPErrorCodes.REQUEST_CANCELLED, "cancelled by the client");
Object* note = lsp_rpc::notification_message(tmem, lsp_types::METHOD__PROGRESS, params);
Object* req  = lsp_rpc::request_message(tmem, id, lsp_types::METHOD_INITIALIZE, params);
```

- `RequestIdKind` 三态：`INTEGER` / `STRING` / `UNKNOWN`。成员**平铺**（不是 `union`），与生成的 `CancelParamsId`
  写法一致：`kind` 决定哪个成员有意义，`write_to` / `read_id` 是仅有的两个读它的人。这样既没有 `union`
  读非活动成员的未定义行为，也不靠调用方自觉——没被选中的那一半只是惰性数据，永远不会被当成 id。
- `equals` 认 tag：`1` 永不等于 `"1"`；两个 `UNKNOWN` 相等（同一种"没有 id"），但 `UNKNOWN` 不等于任何真实 id，
  于是 parse error 的响应不可能误配到某个待回请求上。
- `read_id(Object*)` 同时服务 request、response 和 `$/cancelRequest` 的 params（三者写法相同）：没有 `id` 报 `NO_ID`
  （即通知），`1.5` / `true` / 数组 / 对象报 `BAD_ID`，`null` 归为 `UNKNOWN`。不做宽松强转——强转出来的 id
  对端配不上，比一次明确的拒绝更糟。
- `error_message` 的 `code` 是 `long`：constset 成员需要显式 `(long)` 转换（C3 不允许 constset→整数的隐式转换）。

## 测试策略

五层加反射，全部是 `@test`，`c3c test` 一把跑完（510 个）：

1. **生成式往返（439 个）**：对每个可构造的类型，`blank_*` → `to_object` → `json::marshal` → `json::parse` →
   `decode_*` → `to_object` → `marshal`，比对两次 JSON 文本完全一致。这层保证"编码器和解码器互为逆"，
   任何字段名、可选性、tag 处理错误都会被抓到。88 个类型被跳过（`LSPAny` 之外含 DOM 指针、或依赖 `SelectionRange`
   递归指针等无法用 `blank_*` 造出稳定实例的），跳过原因写在生成器里。
2. **行为测试（14 个，`test/spec_test.c3`）**：三态（缺键 / null / 有值）、`Field` 方法族与 `Maybe`、`InitializeParams`
   的 or 字段与 `workspaceFolders` 变体、缺失必需键报 `MISSING_FIELD`、or 变体判别、literal 变体、map、诊断结构、
   字符串枚举开放集合、`SelectionRange` 递归、`LSPAny` 透传、`blank_*` 不变量、方法表查询。
3. **对抗性测试（14 个，`test/edge_case_test.c3`）**：真实客户端会发、但"干净往返"测不到的东西——整数写进 `decimal`、
   `integer` / `uinteger` 的两端边界（`±2^31`、`2^31-1` 接受，越界拒绝）、浮点写进 `integer`、必需键为 `null`、
   未知枚举值、`DocumentFilter` 三个变体的判别、UTF-8 消息与 `Content-Length` 字节数、`Content-Type` 带 charset、
   长度前导零 / 空白 / 负数 / 接近 `usize.max`，以及一份完整的 `textDocument/publishDiagnostics` 负载
   （`code` / `codeDescription` / `tags` / `relatedInformation` / `data` 全带）解→编→再解。
4. **帧协议测试（12 个，`test/rpc_test.c3`）**：编码形状、带 `Content-Type` 往返、半包（头不全 / 体不全）、
   缺长度 / 坏长度 / 坏头行、小写头名、多帧流（顺序、游标、残缺尾巴不计数），以及批量体被 `BATCH_NOT_SUPPORTED` 按名字拒绝。

5. **信封测试（16 个，`test/message_test.c3`）**：`1` 与 `"1"` 互不相等；整数 id 出线后仍是数字、字符串 id 仍是字符串；
   成功响应即使没有返回值也必须带 `"result": null`；错误响应没有 `result`、成功响应没有 `error`；`error.data` 给了才写；
   通知不写 `id`、没有 `params` 时不写 `params`；请求连同参数走完整帧再解回来；`1.5` 与 `true` 作为 id 被 `BAD_ID` 拒绝；
   `id: null` 归为 `UNKNOWN` 并能原样写回；带引号、反斜杠、制表符、换行与多字节字符的 id 经帧往返字节不变；
   `$/cancelRequest` 的 params 与请求 id 直接可比；`UNKNOWN` 永远不等于真实 id；四种信封都写 `jsonrpc: "2.0"`。

6. **注解反射（8 个，`test/since_attr_test.c3`）**：`@Since` 到底有没有落成 tag，只有读一次才知道——`CallHierarchyPrepareParams`
   读出 3.16.0、`DiagnosticTag` 读出 3.15.0、`Range` 确认没有 tag、成员 `FoldingRange.collapsed_text` 读出 3.17.0、
   可选成员 `InitializeParams.locale` 读出 3.16.0、联合包装 `DocumentFilter` 读出 3.17.0、`$if ... has_tag` 编译期分支可用、
   `ServerInfo` 这类"实体版本带说明"的 tag 里只有裸版本号（无空格）。

第 1 层管"形状对"，第 2、3 层管"语义对"，第 6 层管"文档里写的版本在代码里真的读得到"，而 `tools/audit.py` 管第 1 层到不了的地方：它不跑 C3，
直接拿生成结果和 metaModel 对表——每个结构的扁平化属性集合与可选性必须完全相等，每个枚举的每个取值必须在场，
方法表必须恰好覆盖 95 个方法，1054 个编解码函数必须都带文档块并写明 `@return`，每个整数成员必须有对应的 `@require`，
文档里不许出现 `<summary>` 一类的 XML 标签、`//!` 假注释或反引号描述。
`@Since` 另有五条：带版本的声明必须有 tag 且版本相等、没有版本的不许有 tag、alias 不许有 tag、tag 不许写在文档块里、
成员的 tag 与散文行都必须是 metaModel 说过的那个版本。
信封另有两组规则：生成的 `lsp_types.c3` 里不许出现四个信封类型名或 `jsonrpc` 字面量（base protocol 不属于 metaModel），四个构造器必须各写 `jsonrpc`、`result` 与 `error` 严格二选一、通知既不许写 `id` 也不许调 `write_to`，`RequestId.write_to` 的三个 tag 必须都落笔到 `id` 成员。
它还核两件"文档与代码必须同源"的事：每个封闭整数枚举的判值函数列出的值必须与 metaModel 完全一致且确有解码点调用它，每个解码函数体里 `return X~` 出现的 fault 必须写在自己的 `@return?` 里。

结果是 `387/387 结构、1095 个 @Json 线名、203 个声明 tag + 183 个成员 tag、40 枚举（22 封闭设防 / 3 开放放行）、95 方法、1054 文档、10 个整数联合变体全部设防、4 个信封构造器、0 差异`。

## 与 gen-lsp-types 的差异

| 方面 | gen-lsp-types (Rust) | 本仓库 (C3) |
| --- | --- | --- |
| 可选字段 | `Option<Option<T>>` | `Field{T}`：`present` / `is_null` / `value` + 方法族 |
| 联合类型 | `#[serde(untagged)]` enum | `struct` + `kind` tag 枚举 + 每变体一字段，解码按必需键数降序试探 |
| 字符串枚举 | 真 enum + `Unknown(String)` 兜底 | `alias = String` + 常量（开放集合，不丢信息） |
| 整数枚举 | newtype + 常量 | `constset` |
| URI | `Uri` newtype 包 `String` | `alias = String` |
| 编解码 | serde derive | 生成 `T.to_object(&self, Allocator)` + `decode_t(Allocator, Object*)` |
| JSON 键名 | `#[serde(rename)]` / 成员名 | 成员 `@Json("wireKey")` 注解，落成 `@tag("json", ...)`，编译期可反射 |
| 批量消息 | 交给传输层，通常静默忽略 | `lsp_rpc::is_batch_body` + `single_message`，抛 `BATCH_NOT_SUPPORTED` |
| 枚举越界 | serde 反序列化默认拒绝整条消息 | 封闭集合拒绝（`DECODE_ERROR`），开放集合原样保留 |
| JSON 表示 | `serde_json::Value` | `std::collections::object` 的 `Object*` DOM |
| 递归类型 | 天然可 `Box` | 值语义会无限大，唯一成环的 `SelectionRange` 用指针 |
| 构造便利 | `Default` 派生 | `blank_<snake>(Allocator)`（map 初始化、必需字段递归填充） |
| 方法元数据 | 常量 | `method_kind(String)` + `method_info(MethodKind)` |
| 分帧 | 依赖 tower-lsp / 传输层 | 额外自带 `lsp_rpc`（`Content-Length` 帧编解码） |

两个实现取舍：

1. **不用 std 的反射 marshalling**。`json::marshal` 会把结构体所有成员都写出来，无法表达"这个可选键没出现"，
   所以逐类型生成 `to_object` / `decode_*`。
2. **decode 是自由函数**。C3 方法首参必须是自身类型，`fn InitializeParams? InitializeParams.from_object(...)` 被编译器拒绝，
   因此解码入口是 `fn InitializeParams? decode_initialize_params(Allocator a, Object* _o)`。

## 规模（metaModel 3.18.0）

| 类别 | 数量 |
| --- | --- |
| `struct`（`extends` / `mixins` 已扁平化） | 387 |
| 匿名 `or` 类型（struct + `...Kind` tag 枚举） | 137 |
| `constset`（整数枚举） | 25 |
| `alias` 合计 | 26（21 个 `= String`，含字符串枚举与 `DocumentUri` / `Uri` / `RegExp`；5 个结构化别名，如 `LSPArray = Object*`） |
| 字符串枚举常量 | 233 |
| `tuple` | 1 |
| 空对象 `literal` | 2 |
| `blank_*` 构造函数 | 527 |
| 编解码函数的文档块（`to_object` + `decode_*`） | 1054 |
| `@Json` 成员注解（JSON 线名） | 1095 |
| 封闭整数枚举的判值函数（`<name>_is_declared`） | 22（47 处解码点调用；3 个开放集合不设防） |
| `@since` 文档注解 | 588（203 处类型声明 / 183 处成员散文 / 186 处编解码函数） |
| `@Since` 成员 tag（可反射的版本） | 203 个声明 + 183 个成员 |
| `@require` 契约 | 38（24 个标量字段 + 3 个 `uinteger[]` + 11 个联合变体） |
| 手写信封构造器（`lsp_rpc`） | 4（request / response / error / notification） |
| 生成式往返测试 | 439（跳过 88） |

继承注意点：`CreateFile` / `RenameFile` / `DeleteFile` 的 `kind` 与 `ResourceOperation` 重复且类型不同，
生成器保留结构体自己的定义（重新生成时打印 3 条 note）。

## 重新生成

```bash
python tools/generate.py                    # 读 tools/metaModel.json
python tools/generate.py path/to/metaModel.json
python tools/generate.py --self-test        # 只检查保留字表与标识符映射，不写文件
python tools/audit.py [path/to/metaModel.json]   # 生成后核对结构、枚举、方法表、文档格式与契约，有差异则退出码 1
python tools/verify_contracts.py [--c3c PATH]    # 编译并运行两个探针，确认 @require 真的会 abort
c3c docgen                                      # 文档解析自检，产出 docs.html（可用 --json 逐条核对）
```

生成器单文件、只用标准库，流程：

1. 注册所有匿名 `or` / `tuple` / `literal` 并分配唯一名字（重名追加序号）；
2. 扁平化 `extends` + `mixins`（同名属性自有定义优先，并打印 note）；
3. 构造"按值包含"图并 DFS 找环，环上字段降级为指针；
4. 输出 `src/lsp_types.c3`（声明、文档注释、`blank_*`、方法表）、`src/lsp_codec.c3`（编解码 + 文档块 + `@require` 契约）、
   `test/generated_roundtrip_test.c3`（往返测试）、`test/keyword_escape_test.c3`（保留字表编译检查）。

metaModel 来源：

```
https://github.com/microsoft/vscode-languageserver-node/blob/main/protocol/metaModel.json
```

升到 3.19 只需换 `tools/metaModel.json` 再跑一遍。

## 两套工具链：本地 Nu、远端 Python

开发机上有 Nu、有编译器、有我自己调过的路径；CI 机器上只有 Python。所以每个脚本两份，**判定必须一致，措辞不必一致**：

| 步骤 | 本地 | 远端 / CI |
| --- | --- | --- |
| 九步闸门 | `nu tools/gate.nu` | `python tools/gate.py` |
| 结构审计 | `nu tools/audit.nu` | `python tools/audit.py` |
| 打包闸门 | `nu tools/check_package.nu` | `python tools/check_package.py` |
| 契约证明 | `nu tools/verify_contracts.nu --c3c PATH` | `python tools/verify_contracts.py --c3c PATH` |
| 变异回归 | `pwsh -File tools/mutate_nu.ps1` | `pwsh -File tools/mutate_nu.ps1 -Py` |
| 生成器 | —— | `python tools/generate.py` |

`gate.nu` 与 `gate.py` 是同一份九步清单，顺序也一样：audit → `c3c build lsp-types` → `c3c build c3_lsp_types` →
打包闸门 → `c3c test` → example（编译 + 运行）→ uri-demo（编译 + 运行）→ 契约 → `c3c docgen`。
任一步失败就打印该步输出的前 2000 字符，末尾一行 `steps: N failed: M total: X ms`，退出 1。

同机实测（Windows 11、c3c 0.8.6、nu 0.117.0）：

| 入口 | 九步合计 | 墙钟 | 其中审计 |
| --- | --- | --- | --- |
| `gate.nu` | 36.4 s | 43.4 s | 4.6 s |
| `gate.py` | 16.0 s | 21.1 s | 1.4 s |

差距不在被测代码上：除了审计，多出来的部分是两次为契约探针起的 c3c 进程（Nu 用 `^` 起进程、`complete` 收尾，比 `subprocess` 贵）
和 Nu 自身启动、逐元素解释的开销。

`check_package.*` 与 `verify_contracts.*` 这两对仍然**逐字节等价**：`check_package.nu` 里为此刻意写了一个 `pyrepr`
（Python 打印 `['src/**']`，Nu 默认不带引号），四种状态下 stdout 完全相同、退出码相同——正常态、把 target 改回 `sources`
得 6 条 FAIL、删掉 `manifest.json` 得 1 条、版本漂移得 2 条；`verify_contracts.*` 同输出
`contracts verified: 2^31-1 encodes, 3e9 aborts on the @require`，耗时 5.4 s vs 5.5 s，都花在两次 c3c 编译上。

移植时唯一必须改语义的地方：`c3c` 在 Windows 上**无条件**追加 `.exe`，`-o legal.exe` 实际写出 `legal.exe.exe`。
Python 版没暴露，因为 `subprocess` 找不到 `legal.exe` 时会带后缀再试一次；Nu 的 `^` 自己先查路径，直接报
`Command ... legal.exe not found`。所以 `.nu` 版传裸名、后缀只加一次。顺带两句：`str substring -3000..` 在 Nu 里会被当成
flag，`str downcase` 已废弃（用 `str lowercase`）。

**`audit.nu`：按 Nu 写，不按 Python 译**

`audit.py`（697 行）与 `audit.nu`（747 行）断言的是同一组事实：结构成员集、`@Json` 线名、字符串枚举常量集、整数
constset 与 `<enum>_is_declared` membership、codec 文档块与 `@require`、`@since`/`@Since` 双写、信封 builder 与 `read_id`。
区别在写法：`audit.py` 每检查一个结构就回扫一遍源文件，`audit.nu` 先把每个文件读成有类型的桶，之后全部查表。

1. 每个文件读一次，读成有类型的桶（声明 / 声明体 / 成员 / codec 函数 / `alias X = String;` 之后的 `const String` 常量）；
   声明体和常量是同一次游标扫描里分出来的两个桶。
2. 一张 `rows` 表把"声明 + 声明体 + codec 入口 + metaModel 条目"join 在一起，**一行一个 C3 声明**；检查就是一个 `par-each`。
3. 输出面向人：`declarations: 719 — struct 530, alias 26, constset 25, enum 138; codec entries: 1054; findings: 0`，
   不做 repr 对齐，消息直接说人话（`SignatureHelpActiveParameter: integer union arm has no self.kind != guard`）。

曾经有过一份"逐字节等价"的移植（`e651e49`，984 行、35 s，`pyrepr` / `py-str` / `py-list` / `py-val` 约 120 行专为复刻
Python 的 repr）。分工定案之后它没有位置了：两边不共享 stdout，共享的只有判定。文件已删，需要时
`git show e651e49:tools/audit.nu` 取回。

覆盖用 12 处反向变异核对，干净树上 0 报错，**12/12 命中**：

| 变异 | 报出的消息 |
| --- | --- |
| 改 `@Json` 线名 | `Location.uri: wire key uriX != metaModel uri` |
| 改 constset 数值 | `SymbolKind.File: 9 != metaModel 1` |
| 改字符串枚举常量 | `SemanticTokenTypes: constants missing class` |
| 伪造声明级 `@Since` | `NullValue carries @Since("9.9.9") but the metaModel does not version it` |
| 改成员散文版本 | `WorkspaceEdit.change_annotations: no '// Since 3.16.0' prose line` |
| 改 membership 测试 | `InlayHintKind: membership test 1,3 != declared 1,2` |
| 删掉一个声明 | `Location: metaModel wants a struct, found nothing` |
| 删数值 `@require` | `FoldingRange.start_line: numeric member has no @require` |
| 删联合守卫 | `SignatureHelpActiveParameter: integer union arm has no self.kind != guard` |
| 文档块塞 `<summary>` | `src/lsp_rpc.c3:36: XML-style tag inside a C3 doc comment` |
| 改 method 表分支 | `method table missing textDocument/hover` |
| 改 `read_id` 判定 | `read_id: is_null() missing from the tag test` |

速度：`audit.nu` 3.4–4.0 s，`audit.py` 1.5 s，等价版 35 s。比 Python 慢约 2.3 倍，但比等价版快一个数量级；行数比等价版
少 24%（747 vs 984），与 Python 版基本同长——多出来的部分是显式类型标注和分桶。

这张表由 `tools/mutate_nu.ps1` 自动跑：逐条改源码、跑审计、比对消息子串与退出码，然后恢复原文；加 `-Py` 就改跑
`audit.py`，只比对退出码与 `problems: N`（两边的措辞本来就不同）。两边都要能抓住全部 12 条，只守住一半的闸门等于没有闸门。

真跑才会发现的几件事（代码里都留了注释）：

- 检查的主语必须是**全部 719 个 C3 声明**，不能只遍历 387 个 metaModel 结构。`NullValue` 和十个 `...Kind` 联合是
  生成器为匿名联合造的辅助类型，metaModel 里根本没有条目，"伪造 `@Since`"和"删联合守卫"两处变异正好藏在里面。
- `constset` 成员名不能按字面比：`TriggerForIncompleteCompletions` 在 C3 里是 `TRIGGER_FOR_INCOMPLETE_COMPLETIONS`，
  两侧去掉下划线再比大写才稳，否则先报 4 条假阳性。
- 剩余时间集中在入口：`scan-codecs` 约 0.7 s、`rows` 构建 0.3 s、逐行检查 0.35 s，其余是读 57k 行 + `from json` 435 KB。

三段基准（`bench_py.py` / `bench_nu.nu`，两边按对方语义重写过原语，取多次中位）：

| 阶段 | 内容 | Python | Nu | 倍率 |
| --- | --- | --- | --- | --- |
| A | 扫 54k 行 / 1.7 MB 生成源，按形状计数 | 27–33 ms | 60–79 ms | ~2.2× |
| B | 拼 60k 行 / 3.4 MB 文档（逐成员片段 + join） | 37–56 ms | 207–276 ms | ~5× |
| C | 遍历 435 KB metaModel 统计节点 | 18–25 ms | 54–59 ms | ~2.4× |

三段结果完全一致（A 都是 `structs 530 / json_keys 1096 / since_tags 391 / codec_fn 1054 / decoded 1217`，
B 都是 3,457,787 字符，C 都是 `387 结构 / 814 属性 / 40 枚举 / 69 请求`），差别只在速度。

**优化里真正有效的四条**（都属于"别做整表切片、别重复扫同名表"）

1. `skip` / `take` / `slice` 在长列表上是 O(n) 且常数极大：从 19k 行的表里切 50 行要 ~3 ms
   （`for i in 0..399 { $src | skip $i | take 50 }` 实测 1.4 s）。原来自上而下给 527 个编码器各切一段函数体，
   单这一项 4.7 s；换成"一遍扫过 `fn ` / `_o.set(` / `}` 三类行 + 游标归属"后 0.9 s。
2. `$structures | columns | where {|n| (pascal $n) == $c3}` 这种反向查名字，在 527 × 387 上跑了约 80 万次
   `pascal`，`audit-since` 里单这一项就 5 s 出头。建一次 `PascalCase -> metaModel 名` 反查表之后，
   `audit-since` 9.6 → 4.7 s，`audit-codec-docs` 17.5 → 12 s。
3. 全表 `where` 里别放正则：`$codec | where {|l| $l =~ $ENC_RE }`（37.7k 行）换成
   `str starts-with 'fn '` 或 `str contains '_o.set('` 预筛、只在筛出的行上跑 `parse -r`，293 ms。
4. 527 键的映射用 `group-by` + `reduce { insert }` 建，约 20 ms；不要在循环里 `| append` 拼表。

**试过但没效的**（免得下次再走一遍）

- 四处剪枝：props 缓存、`_o.set(` 过滤、`\t` 前缀过滤、声明行前缀过滤——合计落在 ±1 s 噪声内。
- 单个 `skip`+`take` 换成 `slice a..b`：3.7 ms vs 4.3 ms，两者都复制整表，换不来收益。
- 把每个 struct 的 body 用"一遍游标切分"预提取成 `bodies` 表：结构循环 16.7 → 16.0 s，几乎没动。
- 分段计时可信（`date now` 2.3 µs/次）：`codec-keys 0.9 s / 结构循环 16 s / codec-docs 12 s / since 4.7 s / enums 0.9 s / envelopes 0.6 s`。

剩下那 20–30 倍不是算法问题，是 Nu 对每个元素的解释开销：同一段 `props-of` + 反查，放顶层 `each` 里 334 ms，
塞进 387 次的主循环里就要 7.9 s。再往下压只能把主循环拆成 `par-each` 再合并，收益不确定，暂时不做。

`generate.py` 更不值得搬：它 0.23 s，估计搬过去 3–5 s，但 2043 行里全是匿名类型命名、`extends`/`mixins` 扁平化、
按值包含图找环、保留字转义——用一门没有类型检查、没有单步调试、字符串插值还要跟 `$"..."` 转义规则搏斗的
shell 语言重写一遍，收益是负的。

### CI：`.github/workflows/`

`.github/actions/setup-c3c/action.yml` 负责编译器：默认取**最新一次 release**（`gh api .../releases/latest` 在运行时解析 tag，
不把版本写在文件里），需要复现某次失败时给 `version` 输入传具体 tag 即可固定。下载 `c3-linux.tar.gz` / `c3-windows.zip`，
`--strip-components=1` 把归档里那层 `c3/` 拆掉，再把**装着 `c3c` 的目录**写进 `PATH`（c3c 按自身路径找 `lib/`，
所以 PATH 必须指到那一层）。整个目录按 `runner.os` + 解析出的 tag 缓存：上游发版一次，缓存自然失效一次，不会一直用旧编译器。

`gate.yml` 两个 job：

- `gate`，矩阵 `ubuntu-latest` + `windows-latest`：`c3c --version` → `python tools/generate.py --self-test` →
  跑一次 `generate.py` 后 `git diff --exit-code`（手改生成物、或 metaModel 升版忘了重生成，都在这里断）→
  `python tools/gate.py` → 把 `out/c3_lsp_types.c3l` 与 `docs.html` 作为产物上传。触发条件是 `push` 到 `main`、
  任何 `pull_request`、手动 `workflow_dispatch`；同一 ref 的旧运行会被新运行取消。
- `drift`，`windows-latest`：`pwsh -File tools/mutate_nu.ps1 -Py` 跑那 12 条变异（审计是静态分析，不需要编译器），
  再用 `git diff --exit-code` 确认源码确实被恢复了。

`release.yml` 只在 `v*` tag 上跑：先过同一份九步闸门，再核对 tag 去掉 `v` 之后与 `project.json`、`manifest.json` 的
`version` 三处一致（不一致直接失败，不发布），最后把 `.c3l` 与 `docs.html` 附到 GitHub Release。

这套编排就是"本地 Nu 优先、远端 Python 兜底"的直接后果：本机 `nu tools/gate.nu` 一次 43 s 确认，CI 上不需要 Nu
也得到同一个判定。

## 已知限制

- 不做 schema 校验：解码只检查必需键、JSON 基本类型、`integer` / `uinteger` 的规范区间与枚举数值；语义约束
  （`range.start <= range.end`、`character` 不超过行尾、URI 格式）不在范围内。
- 编码侧的区间靠 `@require` 契约，只在 safe / debug 构建生效；`--safe=no` 时契约被编掉，
  那时把 `line` 设成 `3000000000` 仍会写出超规范值。要连 release 都拦住，只能把 `to_object` 改成返回可选值。
- 字符串枚举不校验取值（开放集合），整数枚举的未知值也原样保留——LSP 的枚举是可扩展的，解码比报错更合适。
- or 变体判别是"必需键齐全 + JSON 类型匹配"的启发式，必填键集合完全相同的两个变体按 metaModel 顺序决胜。
- `@Since` 只能在 C3 允许的位置成为 tag：13 个带版本的 alias 与全部 codec 函数只有 `@since` 文档注解，反射读不到；
  docgen 也不渲染成员级属性，成员的具体版本要看 `// Since x` 那行散文，或者用 `$reflect(T.m).get_tag("since")` 在代码里读。
- `LSPAny` 是 DOM 指针，生命周期跟随传入的 `Allocator`，解码时要保证分配器活得比数据久。
- 批量数组按规范拒绝、信封与请求 id 已有，缺的是**会话状态机**：不跟踪 pending 请求、不区分 `initialize` 前后、
  不自动回 `-32800`。`$/cancelRequest` 需要调用方自己的 pending 表配合 `RequestId.equals` 处理——库不代发响应，
  因为规范把它定义为建议性的，替使用者回包只会掩盖真正的并发问题。
- `c3c build lsp-types` 产出的 `out/lsp-types.lib` 里没有可链接的 LSP 符号：C3 静态库只保留被外部引用的符号，
  而本项目没有 `@export`（把 1054 个函数导成 C ABI 没有意义），实测往 `lsp_rpc` 里塞一个 400 字节的未引用字符串，
  产物字节数一点没变。分发请用 `out/c3_lsp_types.c3l`（source lib）；`.lib` 只当"整库能编过"的检查。
- `blank_*` 造出的是"能编码出去的最小实例"，不是语义上有意义的默认值（比如 `Position` 是 `{0,0}`）。
- 编辑器侧的 URI 校验（scheme、百分号编码、Windows 盘符、`file:///C:/` 与 `file:///c%3A/` 的等价）
  不做：`DocumentUri` 只是 `String`，要在服务端入口自己写一次归一化。

## 许可与归属

本仓库以 MIT 许可发布，全文见 [`LICENSE`](LICENSE)。

- LSP metaModel 数据来自 microsoft/vscode-languageserver-node（MIT）。
- 设计参照 ribru17/gen-lsp-types（MIT）。
- 生成产物（`src/lsp_types.c3`、`src/lsp_codec.c3`、`test/generated_roundtrip_test.c3`、`test/keyword_escape_test.c3`）
  由 `tools/generate.py` 产出，同样在 MIT 条款下使用；重新生成不改变许可。
- 标准库 API 的用法参照 C3 0.8.6 自带文档与 `lib/std`（MIT）。

