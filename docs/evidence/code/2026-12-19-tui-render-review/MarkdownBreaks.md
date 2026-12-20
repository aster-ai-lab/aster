# Markdown parser and terminal examples

R148 used `crates/terminal/crates/codegen/aster-markdown/src/parse.rs` at SHA-256 `84d342082b1a7bf00f3aa4fb256ffb5c750c9e39ef17a62a9f5acd54d06e03f8`.

The temporary diagnostic build recorded each match arm during a one-shot
pretty render with the default style, no syntax engine and table width 64.
For shared patterns the actual matched tag distinguishes the alternatives.
Counts refer to those runs only. The separate PTY sessions used paired
CLI builds 51d68804 and 2c6b9bd3. They do not establish the internal
call count for either executable. The examples below omit the blank line
and ENDMARK added by the PTY fixture.

| Source | Handler | Pattern | Input and hits |
|---|---|---|---|
| 709 | `on_event` | `Tag::Heading` | [heading](#heading) × 10 |
| 713 | `on_event` | `Tag::Emphasis` | [inline](#inline) × 1, [styled](#styled) × 3, [heading](#heading) × 1, [links](#links) × 2, [notes](#notes) × 1 |
| 714 | `on_event` | `Tag::Strong` | [inline](#inline) × 2, [styled](#styled) × 3, [heading](#heading) × 1, [links](#links) × 1, [quote](#quote) × 1, [table](#table) × 1, [math](#math) × 1, [notes](#notes) × 1, [combining](#combining) × 1 |
| 715 | `on_event` | `Tag::Strikethrough` | [inline](#inline) × 1, [heading](#heading) × 1 |
| 716 | `on_event` | `Tag::Link` | [links](#links) × 5, [table](#table) × 1 |
| 716 | `on_event` | `Tag::Image` | [links](#links) × 2 |
| 717 | `on_event` | `Tag::CodeBlock` | [quotecode](#quotecode) × 1, [double](#double) × 1, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [literal](#literal) × 2, [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 730 | `on_event` | `Tag::CodeBlock` | [quotecode](#quotecode) × 1, [double](#double) × 1, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [literal](#literal) × 2, [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 744 | `on_event` | `Event::Start` | [quotecode](#quotecode) × 4, [double](#double) × 5, [offset](#offset) × 4, [quoteplain](#quoteplain) × 4, [inline](#inline) × 5, [hard](#hard) × 2, [quotehard](#quotehard) × 3, [listhard](#listhard) × 3, [literal](#literal) × 2, [styled](#styled) × 4, [heading](#heading) × 11, [links](#links) × 9, [quote](#quote) × 10, [ordered](#ordered) × 10, [table](#table) × 20, [quotetable](#quotetable) × 14, [code](#code) × 4, [math](#math) × 6, [html](#html) × 3, [notes](#notes) × 8, [alert](#alert) × 10, [listcode](#listcode) × 7, [combining](#combining) × 7, [listtable](#listtable) × 16, [indent](#indent) × 3, [listindent](#listindent) × 6, [plainfence](#plainfence) × 3, [listfence](#listfence) × 6 |
| 745 | `on_event` | `Event::End` | [quotecode](#quotecode) × 4, [double](#double) × 5, [offset](#offset) × 4, [quoteplain](#quoteplain) × 4, [inline](#inline) × 5, [hard](#hard) × 2, [quotehard](#quotehard) × 3, [listhard](#listhard) × 3, [literal](#literal) × 2, [styled](#styled) × 4, [heading](#heading) × 11, [links](#links) × 9, [quote](#quote) × 10, [ordered](#ordered) × 10, [table](#table) × 20, [quotetable](#quotetable) × 14, [code](#code) × 4, [math](#math) × 6, [html](#html) × 3, [notes](#notes) × 8, [alert](#alert) × 10, [listcode](#listcode) × 7, [combining](#combining) × 7, [listtable](#listtable) × 16, [indent](#indent) × 3, [listindent](#listindent) × 6, [plainfence](#plainfence) × 3, [listfence](#listfence) × 6 |
| 746 | `on_event` | `Event::Text` | [quotecode](#quotecode) × 3, [double](#double) × 3, [offset](#offset) × 3, [quoteplain](#quoteplain) × 3, [inline](#inline) × 10, [hard](#hard) × 4, [quotehard](#quotehard) × 4, [listhard](#listhard) × 4, [literal](#literal) × 2, [styled](#styled) × 4, [heading](#heading) × 11, [links](#links) × 9, [quote](#quote) × 7, [ordered](#ordered) × 6, [table](#table) × 12, [quotetable](#quotetable) × 9, [code](#code) × 4, [math](#math) × 6, [html](#html) × 6, [notes](#notes) × 11, [alert](#alert) × 5, [listcode](#listcode) × 5, [combining](#combining) × 7, [listtable](#listtable) × 9, [indent](#indent) × 3, [listindent](#listindent) × 3, [plainfence](#plainfence) × 3, [listfence](#listfence) × 3 |
| 892 | `on_event` | `Event::Code` | [inline](#inline) × 1, [heading](#heading) × 1, [table](#table) × 1, [combining](#combining) × 1 |
| 902 | `on_event` | `Event::InlineMath` | [math](#math) × 3 |
| 938 | `on_event` | `Event::SoftBreak` | [inline](#inline) × 1, [links](#links) × 1 |
| 961 | `on_event` | `Event::HardBreak` | [inline](#inline) × 2, [hard](#hard) × 2, [quotehard](#quotehard) × 2, [listhard](#listhard) × 2, [styled](#styled) × 2, [listcode](#listcode) × 1 |
| 980 | `on_event` | `Event::Html` | [html](#html) × 3 |
| 985 | `on_event` | `Event::InlineHtml` | [html](#html) × 5 |
| 1015 | `on_event` | `Event::DisplayMath` | [math](#math) × 1 |
| 1056 | `on_event` | `Event::FootnoteReference` | [notes](#notes) × 3 |
| 1063 | `on_event` | `Event::Rule` | [inline](#inline) × 1 |
| 1087 | `on_event` | `Event::TaskListMarker` | [quote](#quote) × 2, [listcode](#listcode) × 2 |
| 1241 | `on_start` | `Tag::BlockQuote` | [quotecode](#quotecode) × 1, [double](#double) × 2, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [quotehard](#quotehard) × 1, [quote](#quote) × 2, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5 |
| 1241 | `on_start` | `Tag::List` | [listhard](#listhard) × 1, [quote](#quote) × 1, [ordered](#ordered) × 2, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1241 | `on_start` | `Tag::Item` | [listhard](#listhard) × 2, [quote](#quote) × 2, [ordered](#ordered) × 4, [listcode](#listcode) × 2, [combining](#combining) × 3, [listtable](#listtable) × 2, [listindent](#listindent) × 2, [listfence](#listfence) × 2 |
| 1241 | `on_start` | `Tag::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1252 | `on_start` | `Tag::Paragraph` | [quotecode](#quotecode) × 2, [double](#double) × 2, [offset](#offset) × 2, [quoteplain](#quoteplain) × 2, [inline](#inline) × 2, [hard](#hard) × 2, [quotehard](#quotehard) × 2, [styled](#styled) × 2, [heading](#heading) × 1, [links](#links) × 2, [quote](#quote) × 4, [ordered](#ordered) × 4, [table](#table) × 1, [quotetable](#quotetable) × 3, [code](#code) × 2, [math](#math) × 4, [html](#html) × 2, [notes](#notes) × 4, [alert](#alert) × 5, [listcode](#listcode) × 3, [combining](#combining) × 2, [listtable](#listtable) × 3, [indent](#indent) × 2, [listindent](#listindent) × 2, [plainfence](#plainfence) × 2, [listfence](#listfence) × 2 |
| 1253 | `on_start` | `Tag::FootnoteDefinition` | [notes](#notes) × 2 |
| 1257 | `on_start` | `Tag::Heading` | [heading](#heading) × 7 |
| 1302 | `on_start` | `Tag::BlockQuote` | [quotecode](#quotecode) × 1, [double](#double) × 2, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [quotehard](#quotehard) × 1, [quote](#quote) × 2, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5 |
| 1348 | `on_start` | `Tag::CodeBlock` | [quotecode](#quotecode) × 1, [double](#double) × 1, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [literal](#literal) × 2, [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 1413 | `on_start` | `Tag::HtmlBlock` | [html](#html) × 1 |
| 1419 | `on_start` | `Tag::List` | [listhard](#listhard) × 1, [quote](#quote) × 1, [ordered](#ordered) × 2, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1420 | `on_start` | `Tag::Item` | [listhard](#listhard) × 2, [quote](#quote) × 2, [ordered](#ordered) × 4, [listcode](#listcode) × 2, [combining](#combining) × 3, [listtable](#listtable) × 2, [listindent](#listindent) × 2, [listfence](#listfence) × 2 |
| 1455 | `on_start` | `Tag::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1459 | `on_start` | `Tag::TableHead` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1465 | `on_start` | `Tag::TableRow` | [table](#table) × 3, [quotetable](#quotetable) × 2, [listtable](#listtable) × 2 |
| 1471 | `on_start` | `Tag::TableCell` | [table](#table) × 12, [quotetable](#quotetable) × 6, [listtable](#listtable) × 6 |
| 1478 | `on_start` | `Tag::Emphasis` | [inline](#inline) × 1, [styled](#styled) × 1, [heading](#heading) × 1, [links](#links) × 2, [notes](#notes) × 1 |
| 1484 | `on_start` | `Tag::Strong` | [inline](#inline) × 1, [styled](#styled) × 1, [heading](#heading) × 1, [links](#links) × 1, [quote](#quote) × 1, [table](#table) × 1, [math](#math) × 1, [notes](#notes) × 1, [combining](#combining) × 1 |
| 1490 | `on_start` | `Tag::Strikethrough` | [inline](#inline) × 1, [heading](#heading) × 1 |
| 1496 | `on_start` | `Tag::Link` | [links](#links) × 3, [table](#table) × 1 |
| 1496 | `on_start` | `Tag::Image` | [links](#links) × 1 |
| 1660 | `on_end` | `TagEnd::Emphasis` | [inline](#inline) × 1, [styled](#styled) × 1, [heading](#heading) × 1, [links](#links) × 2, [notes](#notes) × 1 |
| 1667 | `on_end` | `TagEnd::Strong` | [inline](#inline) × 1, [styled](#styled) × 1, [heading](#heading) × 1, [links](#links) × 1, [quote](#quote) × 1, [table](#table) × 1, [math](#math) × 1, [notes](#notes) × 1, [combining](#combining) × 1 |
| 1674 | `on_end` | `TagEnd::Strikethrough` | [inline](#inline) × 1, [heading](#heading) × 1 |
| 1680 | `on_end` | `TagEnd::CodeBlock` | [quotecode](#quotecode) × 1, [double](#double) × 1, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [literal](#literal) × 2, [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 1698 | `on_end` | `TagEnd::Link` | [links](#links) × 3, [table](#table) × 1 |
| 1698 | `on_end` | `TagEnd::Image` | [links](#links) × 1 |
| 1705 | `on_end` | `TagEnd::TableCell` | [table](#table) × 12, [quotetable](#quotetable) × 6, [listtable](#listtable) × 6 |
| 1720 | `on_end` | `TagEnd::TableRow` | [table](#table) × 3, [quotetable](#quotetable) × 2, [listtable](#listtable) × 2 |
| 1730 | `on_end` | `TagEnd::TableHead` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1738 | `on_end` | `TagEnd::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1808 | `on_end` | `TagEnd::BlockQuote` | [quotecode](#quotecode) × 1, [double](#double) × 2, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [quotehard](#quotehard) × 1, [quote](#quote) × 2, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5 |
| 1808 | `on_end` | `TagEnd::List` | [listhard](#listhard) × 1, [quote](#quote) × 1, [ordered](#ordered) × 2, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1808 | `on_end` | `TagEnd::Item` | [listhard](#listhard) × 2, [quote](#quote) × 2, [ordered](#ordered) × 4, [listcode](#listcode) × 2, [combining](#combining) × 3, [listtable](#listtable) × 2, [listindent](#listindent) × 2, [listfence](#listfence) × 2 |
| 1808 | `on_end` | `TagEnd::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1824 | `on_end` | `TagEnd::Paragraph` | [quotecode](#quotecode) × 1, [double](#double) × 1, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [inline](#inline) × 2, [hard](#hard) × 2, [styled](#styled) × 2, [heading](#heading) × 1, [links](#links) × 2, [quote](#quote) × 1, [ordered](#ordered) × 1, [table](#table) × 1, [quotetable](#quotetable) × 1, [code](#code) × 2, [math](#math) × 3, [html](#html) × 2, [notes](#notes) × 4, [listcode](#listcode) × 1, [combining](#combining) × 2, [listtable](#listtable) × 1, [indent](#indent) × 2, [plainfence](#plainfence) × 2 |
| 1825 | `on_end` | `TagEnd::Heading` | [heading](#heading) × 7 |
| 1826 | `on_end` | `TagEnd::CodeBlock` | [literal](#literal) × 2, [code](#code) × 2, [indent](#indent) × 1, [plainfence](#plainfence) × 1 |
| 1827 | `on_end` | `TagEnd::BlockQuote` | [quotecode](#quotecode) × 1, [double](#double) × 1, [offset](#offset) × 1, [quoteplain](#quoteplain) × 1, [quotehard](#quotehard) × 1, [quote](#quote) × 1, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5 |
| 1828 | `on_end` | `TagEnd::List` | [listhard](#listhard) × 1, [ordered](#ordered) × 1, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1829 | `on_end` | `TagEnd::Table` | [table](#table) × 1 |
| 1830 | `on_end` | `TagEnd::HtmlBlock` | [html](#html) × 1 |

## quotecode

````json
"> Intro\n>\n>     left()\n>     next()\n>       inside()\n\nEnd"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `16ea899de39e55e4dcb8899bef184f2452ed56889f8c461f3889174fcc0b26e3` | `7e249697f0aacbff17d2c14b9c463994717097c2855765d8aab3417f2f9d9e6d` |
| 32 | `b2a02a9d9d5986615780d7c7726087cf45a56a576d47434c012a7b5c1bc337f1` | `ef9c759ae50dca1802218848b27496e9e61f063ff2e164c178bd62b65a680b93` |
| 44 | `d1772416d90e482d44c0a9033a0ef4a71e008e3307fb2bfb2061026063188425` | `ba696f7540fad53455f3a9221b6653df0deaf2eaaa5f029ddd9013bd79394a84` |
| 72 | `45e8dd4b17b392fdc74c9e18f7f22430263c00db7fca4cc6ad53eabb2fa4fa8f` | `337e1005f01f2d4dfe20717709b6520d1b4dd27b6e4fb0ba9d9f7619b05e7795` |
| 112 | `7ce8b3979815dcc7a577c0c9445d941aecc7f0aebc5684c96600ca14db0359ff` | `4cfb6040b136e6cc352de23b1fef6224b8421fc351ffb15faf6b541ea2ba5862` |

## double

````json
"> > Intro\n> >\n> >     left\n> >       next\n> >     end\n\nDone"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `3ff410bd3bd76205fb179e058df73bcb558a094e64a8ef7f43b171f174d57159` | `f7e56c64248c0ec3b20ccf516868f6e4618a60a88199a26035cce7430647d7de` |
| 32 | `5a439f4245af14c9be7813e5979f08f3f410d752ad3c5b60beb0aa9ac78273f0` | `615253632d07058839a667f29e041563318c071d46263c60308579b5bc2e5ea0` |
| 44 | `a4d845e8fcc6e3e50e88d0cfe507b0a9e041a30f9295993f12035b89fa41ff77` | `c797ffbbbd74bd13d6f38ccbf272bf20bb59b434366b9de334eea04c122a28c2` |
| 72 | `459940feb6d22766515d52c1925ab1e15893f89899ebe93745b24e659be60cad` | `d2ec755af00889ff86ee4ad8fc8dee6ee26fc1670c1d600c7e48eeb6e355e02e` |
| 112 | `22e5bd1ba3b93c098335b703301ec201c6cb1513729e7b7ece2d8f80d638a025` | `34bb7524be18fea9cb32d420ee7c429dd2cc24248f614afa8c8503e1efd77694` |

## offset

````json
"  > Intro\n  >\n  >     left\n  >       next\n  >     end\n\nDone"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `34f0158d740c14f3f2a1ca3b3e7b45ec6f757f86e1a7ea39727017e6e1d8ab00` | `8049ec05f83edca251d960641fafbbefd07990b90758dc8e14b2f4b3bc60ea7a` |
| 32 | `154a997eb9c3f1186c1fb9ecc434f1088856b62235da847c71313826bd6e970e` | `a31432c86f0ec3d267e30f742d8f34c594a6808dc1e30741215888148bb88a7b` |
| 44 | `ee50a95c7dfa2eba6b8272c6d0017b97dd8a72caa9c945e494716c12447c792d` | `441d9c4e3bd181cd994b763006cf481486b6190b8e6bfec747c2124c2525c442` |
| 72 | `601e006257d10f73bba1a70dc531d5c770f68ef9fd6976cb54eeb81d68105c5b` | `ea8bf44d54ba523c498ea129caa832bb5c6ca0c7dd7f2485e6e171d230a48754` |
| 112 | `ca7b457a6b584eeceb7bd6b4bbf99fc526e4870b61b112998c0a32eddf28c781` | `1f7314b2f9991461826ab249e7911e64b673fd0fe5eb758b563caa0efa3e4a8b` |

## quoteplain

````json
"> Intro\n>\n> ~~~\n> left\n>   next\n> end\n> ~~~\n\nDone"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `36b4b4cd07609b28cf76226af5159070b085eb8a2f56c485eafbd3a3b54ea5a9` | `36b4b4cd07609b28cf76226af5159070b085eb8a2f56c485eafbd3a3b54ea5a9` |
| 32 | `05db010060cc2e3d8ca58ea5af8c48ae8e7f8bf872d9d2520b9b188bacbbdb84` | `f44a4ae69af8befe9193f2f56ee190276edc06e62f6d097ac9e758404c097a74` |
| 44 | `3436765c44faba5309cfb1fe2863b86f5a625b8a2c2715667ebd3cbef26a62ee` | `3ff56d3aee0faaa18e5953f825281ceec55c976494bc949e91e16223869d9367` |
| 72 | `fa012531f0b7404e01c34daddb234e8f340faacc0b3c6e577dac32b41965b155` | `774264555cac4253887ceae3f1effecbd8f1d86da6502fda7abb2bf06ee17fe4` |
| 112 | `235cfa4607564626d2ba6589ad0793e818119ef83f0251eb2fccae58ef94293b` | `2ead3e725c6b83c76f3b0da240183703546dfdd2df246bf68b896ad95c7246a3` |

## inline

````json
"One **bold and *inner***.\nTwo ~~old~~ ~single~.  \nThree `a < b`\\\nFour &amp; 2 < 3.\n\n---\n\nTail."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `715419d34f5a94c95aff45f02f2e8fda897395b9a23a602073c450849744986c` | `61fb8e56033684f9033b41d0730e82bd3f1cb5807b61bed0868a9a266998312c` |
| 32 | `d5038709d4185f07846399793d66f2069f7ec1cc69efe217d08f96bbe0c4e5aa` | `c62a6b9d573c201538070ee2bfd8b049ba129d515781b3c4bf791e639409f64c` |
| 44 | `07e9c165c8c3a47678142f133ad9580239f41c70b7be26344e797d8efdac7b49` | `51d800c2a76b04659f22caf94df61cd28070727908e88cd43b6bd2f49f28a21a` |
| 72 | `7acdca244d172148c8aed3e9e2d82720c178733b1693ddfe94f2767abf9be916` | `c4bce243587e7706d9a7f7cc8d2f3bca2f2fef6ecefc561c261211c96d74a52b` |
| 112 | `c042785d7407a6854de56554085dbca70b0c323f1fadeb0af57256d5faa0a5c8` | `fb1c46ce2cb8184236f559773a342d35ed905e90491f605e4b3313a4ecbdb2a9` |

## hard

````json
"Left\\\nRight\n\nAlpha  \nBeta"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `dad3d11e07fb241247a5e8da75e523922b58ac82fa753766972fa2fd305525b7` | `70a8c0b83aa8dd5739ded844f5489f8646bfb8c98ea9cbd0125f1a38c2646765` |
| 32 | `0e85a55b58a40b4cbec8c22a0a8dfd537dbec2006c69cd0649fcc663a765220a` | `ed15898620cec2a86feb6fba2555cc6596785d49eed7b9ee941f9410ff00626e` |
| 44 | `42f60e79895f62aeac33e6974442b10bfaa129592f249c545b10194fc07253c7` | `9035a7c9aaeb44761daa6627cfebe3379df2bbe9656fbd88216c1ea67ff1dc4b` |
| 72 | `bfc7f727da213645b2634036ebf7747e3f5936917db547dcebe034d305c9f5a1` | `ffd1f77e20e0b4ed051936838165f6e7243c5dc15a96046ca0e2761db695a0bc` |
| 112 | `ebe21eb9cf13af311796a6c3059d7b6581ab6ddb01b8e48533bad2ae1bbd62a2` | `f09993802f1c2c3bb7d7d7850aa648dcba203fb1b5d095c5b2ed07ff202d9ef6` |

## quotehard

````json
"> Left\\\n> Right\n>\n> Alpha  \n> Beta"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `027de785970a704c185744cbb921e27a7c70afbb19ecf1eeda202fc74fb22466` | `7b3fc74c9614ca5e2d38809adbc3af326c26f64a8ca56c6385ed571eb79cbda8` |
| 32 | `732d45b88717bc5d6a309cb59108a73c8d0bf1a9f4c2eb349003f6c470bf5ae6` | `9a966139c9f924d326751ae0e4f322bb8fa8fac0f94751372d3b92c64ad79682` |
| 44 | `d9847e5d04e265694e3dc952d65106a3af58c3ee33381f73f879fb58599028db` | `ed06efa014b35e4f6cb6bc3c393ae65e2915a15ce8ff2c270eb9cb06e20cef34` |
| 72 | `194d9e8706f3c343a3f6c6cf837246d9d9e9421a6110c9ada3635450aa4c7060` | `eca912e178c9d1df68430ce48e38879dcc9234e6866163a590e364ec691c24bf` |
| 112 | `77f1452368ccb48029533a1ec38e55a7a3c3df4026aa602a4a9f99fc29124d8c` | `4807bae9c0f82e3d37ae2e72ac88d8735123dea472deb27ecfdaedde034468b8` |

## listhard

````json
"- Left\\\n  Right\n- Alpha  \n  Beta"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `7ecba2bfd5b9d6f4e0b7353bb8cb7fe6d9336d8bdc98c15f2282a344684aeec7` | `c2e1147a625a4a94463e6db07f1fe7ec84307eaec55b8f6bb7a103cb79a5fb29` |
| 32 | `34f30073831b9b748e191159fcc98238bf891f92300fd3f5dbdfd0d927c32447` | `ced88cd879c29087996c4b38fe3d723f5fae6800fb7b24818c0fe2351958ab0a` |
| 44 | `532488a6bc1bf344266d93ed6a08d5862ec1e2c37e046c81ac79fe01ea75f4cf` | `663b23ba29a0e62b30679ac13f5e4bb37974ba7b910bb5bf640f6951c014dfd2` |
| 72 | `8dd0c97b40a21080dfa7f4a095f7d95ea6356a0e4c2f345cc5cdd5c3f3dca9f8` | `cb360319be9bd65f7d666891f56bb174742d4b3db7426918418c99005b99d205` |
| 112 | `919f29eb4064ef5e903819516d8bdc810ea688e528dda6f79f487901d11c9d8f` | `dc695ed5e661952f64899de2f716a26b4c729a05f0248243c6b5c17954410659` |

## literal

````json
"    Left\\\n    Right\n\n~~~\nAlpha\\\nBeta\n~~~"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `5ca33f49c5a592fd613c7fde95a87a4ab51b5be147179fc52886312355355b44` | `772f293dc224284651efd6cb1877b7c9f95a2fb674b3a657cfba1894b5254b96` |
| 32 | `b738a433388bc76586d37581a0b8ba607e762d1509f5ab478dae177bbce1083a` | `addf44978267ad1c8eda337c261035e28ca35077518f185450151cbd2822a788` |
| 44 | `39bbaf65148a4067ed30ab018f38721d6c020209f2ed944890960c98ef48ffb0` | `db20cb3a40725e0a5c3e2352bde5ff68f93931a5639609316ad78b7b8f26135b` |
| 72 | `dc6a27cb37da54b538025529ac30a7e7c438f2cfb8367a6663789f78549eb3b1` | `709d6b8b74198ff6af2f485865a9119229b2dcdad3fbde84ecc5a6973696f956` |
| 112 | `31bda7badc021591c8a40d4eb9e07f71a01f459bb00a23bb5718757324608fe9` | `e17f2d9cf2831e9a536048471e32754e54a1866bb8fca0034da7c52bf188ce2d` |

## styled

````json
"**Left\\\nRight**\n\n*Alpha  \nBeta*"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `74468541078f1cf28a3e0991d26389589b7cdab58fa09d484b0dd78d44663cac` | `a36622b6d685c902cc927a8b576e0648b9c51f170c030c1c33e781d7ecd1cf86` |
| 32 | `127428fa974d7d43246f54ed429caf733e93769630f035ce8985138747c6ff23` | `672bde2dff71264c1221709a68e19cb01cb25bffb383288ebbd617e0e262e223` |
| 44 | `e2dd1ac66be2b57411d84c2b8d126980c7dc9ca1d1b79d62282033e573af5678` | `e9d41e5fd4995f704049d88d249a8ba88a994ce7d9beb23a888837383bb758ea` |
| 72 | `365def31ff635ebba5b3304c0586eace921d96027af1b3ff8f8f5d0fd86bcdd5` | `67fb6455a1f27bf98872f367ff8d1228f7e079e21edd8075eb90c7d83a4f744c` |
| 112 | `fe4cd07bddc4b74ce844bce8ee64eb2bc281cdcd083e8079486d8ad906c6a134` | `566e39109596b467c772ed89ee53e7f33919570adafed61c3b640b23bbd42a28` |

## heading

````json
"# Title **strong**\n## Sub *italic*\n### Three ~~old~~\n#### Four §4\n##### Five `code`\n###### Six 中文\nBody follows.\n\nSetext\n------"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `77541c0a952a3f0cc2bd884f1a3a72135d68a3f2681b65cc063f2c52941fc9df` | `e14a085dc8380048491dfd2d5c2464ae144b0f354c80545fc54baa89a2defc9a` |
| 32 | `c0a0495c9ca4baf3487f916fefc9dc223f35b175972c1b039277abbd21a4ce65` | `0a2da488f4f70c24a302900b4916263c1851a97fda7ccbc2245b5f8fad456138` |
| 44 | `4172cbee07c549ff33596d9758969139b6ae8140003dbb7bb4ac0acf7e4491e2` | `c5a5aefce2fc1d375cf6a3ef27125e1e17c0836480f6f9028e4340627819698b` |
| 72 | `24807f439ca3b8554f4e60a8394b5fe528af26d0ea27dd7beef705bb38ca3da5` | `a3b0097e660703173cdfb664b1b68d71b4ff998d2af947400bb18ff5954b447a` |
| 112 | `0326426aca241e2613c42a256751f9e92be2a2771e8982ec01fe6205f15319d9` | `7b93e809d77960fae129690ac3f9b7489032e49292153324e68632a821a83640` |

## links

````json
"[**指南** and *docs*](https://example.org/a?x=1 \"guide\")\n![Figure *one*](image.png \"title\")\n\n[ref][id] <https://example.org>.\n\n[id]: https://example.org/doc"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `5a59f10f7c885b284952e376cc3aae86d88829eebd67818fd5940c4c3e525827` | `575f4f50fa7184e01d195d3c2fbf689b60f0e0162e5526d3835a48ce77778712` |
| 32 | `6077760d74a588b8fab735c2abc7bd793d0d2d8b7429b7b25febb4fd69082ae1` | `1f549f6a4a3cbc50dfb6dbde5133a16ca809c49e3eb1e5d808e71fa94e5f271b` |
| 44 | `5f0bec4192486a1a3e26fda1a57f0486bdf77b53028d9df66a6e6fb24caf0520` | `751233cf5d6b12cd8c8e6d11fc2750ba73efa9f08163a5295fa6c2ca717ab46d` |
| 72 | `b033230176239004a3b9315c278045aff62242c781ac569ab547d44c1f287951` | `b99bc9fb33edf91666891725c664188ed2aa3c51c5daf3fdad3f513705d7a3e0` |
| 112 | `07702e93be3275c723ce07695b23584fcb4d017f36d20f75ec95413189ca942f` | `1cf396ba5662781c5713c4494316e3f73de547135890df1e711427f9b593f673` |

## quote

````json
"> Outer\n>\n> > Inner **深**\n> >\n> > - [ ] todo\n> > - [x] done\n>\n> Back.\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `ca2e1680316fa29799e8b243689cd9d171421399dcf3141501e0b4d0c668ef20` | `25c03c21d7eeaf80e1e525dab382da8f322828ae5c9078a7851bf6eb1dce9f59` |
| 32 | `78b4eb31e37584ef349429594d23dcf1f33e57843df60648bdb4c83f9cf5a022` | `a3b0a3bdcbecbff7225709908b4a13f07fb629582258380ea5132f6fdbf55cc9` |
| 44 | `39582159c8c68b52ba5997fe5e61ade74a75e9d3497eed6ea0e5b23357a21145` | `c0dc4a79500dad381d4bed6b191efc1e845c3ec0657cbdc29ad185cab1e645a2` |
| 72 | `022c6bb6d629ca5e3366f5df4fe8fd7667e62b31dcbb5e1a4b968b989a1dc291` | `46beb4321497521bd81aea0423e5b90eaa3f6ddf5db454de07bb7a33fbd14dbf` |
| 112 | `2c21a69244b978e70d71e675d0322b7d84c1088fec4cb1e7bf9601fcaf0f5d89` | `19e515b17afb53a7e503cce3e3ae0c891d48219f8ff36850ce01535aa29f7978` |

## ordered

````json
"9. First item\n\n   Second paragraph inside.\n\n   - 子项 alpha\n   - 子项 beta\n10. Last item\n\nAfter list."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `c900280377f110f625d8b63c533a230701ab840eefb4ee2260211ddd0e737117` | `4edf4010c1c81a0a73dd6ab19aae2686d5e78a41a5945a616fde49ce11bf4cd1` |
| 32 | `658976867279aec2c8ee1fd9be0d91b587be8c9081c9b101a3e9889b67ca874e` | `6ed2b8864831d4cd3a2e310ba4fe18df054ccb45a7e2784c7a061a4f1caa134c` |
| 44 | `17e4b26d4fc98cff4f9db12ff2dc7a854ee29934fc09bf8b5b3ee74acdd0cac4` | `091c10448a91667fb8c5bff8b7be7c1bc0b745e5c2966759a39b5c980ae9e797` |
| 72 | `b3c02682fe30dbdf9588378b0d649864718a1c8a63e69e55ecb60cd50d9d6e2c` | `cb182997e334cb93e3372f63d1da0f1c5cd54c2d0ffbb5cb706f3f181ad423c4` |
| 112 | `126335fe8a2df7933cba0517e949e1ecc3c4fd6e0ad3d48e5421ea637f43cbf1` | `5b7d029cb6d39e1b49700795cc816648354abcc29846f3ca4fed8ce58c02acbf` |

## table

````json
"| ID | Label | Ratio |\n|:--|:--:|--:|\n| 7 | **审查** | 12% |\n| 24 | `x\\|y` | 3% |\n| ３０ | [docs](https://example.org) | 77% |\n\nAfter table."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `61de1622af9ad1d9fe67a3c49ddc5d467178b5c8c182af5278b066708a4e4160` | `800f383d42172ad69a59b2f5e411cf8862266062671732d27090628044c90dd8` |
| 32 | `d6e6f0f4b40b32ad881f2ecf363c2de01c9c876429ad534efca82c9c0f4fdaac` | `ef1e43cc1fb9388b5dfde6aebd4431244e77494e98848380bd17ae9280cb8224` |
| 44 | `1b20485a2f73f05121ed10e48cc9397b9cc2b089bb6e84b0ae5ac83d4f2baf21` | `abe3ed9b171ea7d9ed50b2da0a6e2e74745a9fffa63a09f3b30f2d17f7597ec6` |
| 72 | `cfb33ab34a7806e1e51cd6f1407a2b4aacc25a4fd5696d782661942182658b1b` | `549eff86704b6fe1d659ec23fa61b2634162ea8fc8d8f4245044e7ad2054feea` |
| 112 | `e1d78d5b3395194693e0ebdd6bd70c554a30c480cd370c35efe84f3509255ce2` | `39d7205d2c5c66ca31b0f48bfc2a42499d18d977a9df2962d7aead06ce92a198` |

## quotetable

````json
"> Caption\n>\n> | Left | Right |\n> |:---|---:|\n> | 中文 | OK |\n> | more | 12 |\n>\n> Source\n\nOutside"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `3f07954b4b0de091fc79cfaf48f122064b3d41dd4a2592ddd0d3de7033225438` | `7e0f67dd80f7945bc50528b37a13f900e223d836c4d3476f1be3c69a24072199` |
| 32 | `cbb26550767cbb29778a1038ab8db7ef0acf3f1fd37cd71a7b75eeb5021a57d7` | `5af50ed1b8976805db10be2890bded5955d49d372aa172d933cc360e611d096b` |
| 44 | `19cfddf039ec7c18f3c356ca86a9f8546ada44869be54b66329448e9d504048f` | `3e316e03b3da01adb1d058185b60031cc4a6e7529dbcf229fe85e20dcf5b36e5` |
| 72 | `baa3294f1d449f16673178e6454ef639beed17c1ce96bc4ca38a1815697018fa` | `5a34ee869a19f017da385787f31fc48fc24daa4f345678f2aa0308b6d8006e89` |
| 112 | `9ca036b657447462431cfa9a44ff0b7c07c10b45092e0ac8b8764e44db28af6e` | `1a9dadd08abf3e00bc609b4004dea86d2de3600101fd2f7fe288cd52eeaaa543` |

## code

````json
"Before code\n\n```rust\nfn main() {\n    println!(\"你好\");\n}\n```\n\n    let x = 4;\n    let y = 5;\n\nAfter code."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `84558b9cad6f2cc45c0046cfee7668aa7c6aae6e0b47aee1762c585b5da56ae1` | `99b5b4898b77761f3257e8b9d701b411ad3869d5a4050aca805a9c5c5ee49b68` |
| 32 | `b2e813c703c439352a01db8498642aae0574ab0f9ae0ba643dc18f045f8695f6` | `5c2dcd8d10344b1ccf03ccbba95124d16bd664bcb09abe868ed38292b48ce85f` |
| 44 | `aa445e167d74ec9ff8a441774cffb4fc4b028fa03856d7b66eb80ac1a0807930` | `f8a13ac102d47821b0f0b85c01c8432165f903c66f7ae4698616ead09317d740` |
| 72 | `549028abc8c4bd8c152b53f38361652e1f64cda015ffea63b8e4bfe3133ae128` | `23c7d429240fb319e67ce85b54039c7199e846c43eb97dc0a0bf36da58ef1d1f` |
| 112 | `642c7acb0f9617497dcf565fbb1dac31dbe3758749045e4c5f03b307643b1bc2` | `76fef622f1da2bdc9683cb733169118ae7a726b16da02ecf3393f220c6fdf167` |

## math

````json
"Rate $x^2+y^2$ and $\\alpha$.\n\n$$\\frac{a+b}{c}$$\n\n> $\\sqrt{x}$ and **bold**\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `1ed2bb292064afe01f3781bbd64cf0c9fea474b63c1af1accfd3fa6eff62f962` | `4ff38842e242dcba041c550e7980f8a15e4188e996717fb5ae13b7ea7b04c713` |
| 32 | `7082fb864417ec47d4c088d3f0fb1bcede3a7f2a2e8c6e7a9cd32befb41fe1b6` | `cdf5801120152d8ce5f9290e6130fc6c48c47c4906228c1ca2d04414284f4abf` |
| 44 | `8d64896da559f0a9fe4da73b549e042c1b31ee5e95c738afae8758f63fa06ba2` | `23187c1d4ebd098b8c18f64c7f9ebb77e419b250eb96176ac0758f7268bafcd8` |
| 72 | `8f8e5d7c27d290bfd63175ea689a2c45de0817c6add115f13e06f50248ebc6b4` | `5ec80ee60603f5700314e0b7f1c9fb0737f5d5008c42b52328261118b51ae8c2` |
| 112 | `1fc2c79477ea575645762827ef5e5a5243d8ee8028643671b0087faf31ffcce3` | `8d44e1413b380ef485d53a3313cd5a0c54b1d310e6d9af879b2521a005a6a75d` |

## html

````json
"Text <kbd>Ctrl</kbd><br>line <b>next</b>.\n\n<div>\nBlock content\n</div>\n\nAfter HTML."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `70c4986880b96befd97bd3218fbb5594284646821caaf24d6ee9b6ab6e307137` | `8cb150e0ac4dcdc1f52dc93a3ace2d7c82eb4447596bb55243674887ecdd62b3` |
| 32 | `cb7c152e33483e10fb2404b96c99b11138d380c4281247b1725714551b5d6f80` | `5a8a530a619dd329f6cfd1410e87925cb49f61408e966a2b0ffa88753a02e16f` |
| 44 | `f77e38248ae94c2160587030da5397d49bfc7a801aa0a8f7bfedb755faf7bf63` | `5433ac816518e6dd60d10c0c131776ff22ccce6210ca48fe091757788a524298` |
| 72 | `03bb5daece8f1577b7259d102c7912c9bfd0de643c9cd2d69e23de4f142e1d76` | `2b5d254f8199ba45e3526c23f4eff45cfd7685aefd4cf20a441d5e96992a79a1` |
| 112 | `25411c7a57bb429fd2db40afb87eee6380a33f167746161c56a7e41d26f64bd8` | `8b0400b1f102784e14a739e1c6ed29dea60e40416a0bc771cfcda3ce14faf491` |

## notes

````json
"A note[^a] and again[^a].\n\nSecond[^2].\n\n[^a]: Footnote *one*.\n[^2]: Footnote **two**."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `a71df933a4d2a0eaf952e838157ebb3c7f9cec064a7532863f1bc83ecfc5be55` | `a71df933a4d2a0eaf952e838157ebb3c7f9cec064a7532863f1bc83ecfc5be55` |
| 32 | `7c2b1a1728541d070d559c09699de223fcb6fa6776fb45848cab9a39e608107c` | `c6055f5706f024edf342c6dd45559d9d6e2d89216530b371ae118cfd536ab59d` |
| 44 | `1c88be6570e8383ef0475f43f6756f326eac47130fa0be7a953342aba6e73add` | `28917db699b6366e89b955af27357da482e6f2c54dc4fedd6611753a0d0d86bd` |
| 72 | `1a49f1a2ee78d53695def84cdf090309c6ede337c41e3e85686cd3ab55c7517a` | `fe90493939f2c76611a02d14be35eb470cb01d2f27d28f097574de1538ce9697` |
| 112 | `cf1e12d5dc720be6f9e9ddd120eca3dd020aeb7cbec81ad0cd1b5d98ff8839e0` | `190c52918df81a299fe991cff0930c82b42d73eef4b897498a7c0fc2f1f69411` |

## alert

````json
"> [!NOTE]\n> Note text\n\n> [!TIP]\n> Tip text\n\n> [!IMPORTANT]\n> Important text\n\n> [!WARNING]\n> Warning text\n\n> [!CAUTION]\n> Caution text"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `857cc2a4f17c0b2579da92afad38f5eb5334721005eb12bab05aa23835f26f1f` | `1a9bc9c32594c60a96b912e85157d61d1414764e411f62f5a70113ca65812e0b` |
| 32 | `6a2db2029457bce0306060bb8eb4cc4e10cc157c9a32f542472540112b299ff3` | `93b1f4d97b72425773c41aaf10bb61db3b605a5298197ad08c72da75a7f57a37` |
| 44 | `f8527725d9f92ce76f8b4239c6a181b606e93c01bb616f7102ea7a900d31548e` | `48742a927f9c404402c0ab775282def56121f0ac9203b6541d2662987bb73cde` |
| 72 | `8cf63478206ee83944cc458dcaa6222da254ecd014c68a8eb9999368b7530f1e` | `77ce174e9c46232a26682ea6bff084b8822940276381e1f21b940beca8f735cf` |
| 112 | `3343aa945c493bec8e00ed8f062a45231ec22f9e5dee9a385563b590086b7240` | `18743275e20219a8c7eb910f10dcad520c006f11ab6d4b48cbcc8f93657b8628` |

## listcode

````json
"- [x] Executed\n\n  ```sh\n  echo ok\n  ```\n\n- [ ] Pending  \n  更多信息\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `dba9318689f0b1c18f6853c81ed2180768e3aaf04ed6f4292c0b834a7ec249c2` | `dba9318689f0b1c18f6853c81ed2180768e3aaf04ed6f4292c0b834a7ec249c2` |
| 32 | `0aa26ca75c62a533c7fd37baa8030fb853e4f6b9c9ff41a9c0ab866a3b63c899` | `93490d44204cb2c7c8770e0a17fed32e05395b8546cc34741c23c700470f2790` |
| 44 | `0e0fd1224de0157ce25467e5ab30014153aab0111f441bbb512be3bdc24dcb05` | `6978079cbcaff4b887e394547adc176312443c0e1abbc5f1ccb5d2c648d75f1e` |
| 72 | `dc1a8010eb859c7b67ccbbab8ba9a7ca753cb6403697bac7fd926772532fff0d` | `fe875e87e4f8e96d5222f8c8782ab04701fabd830fdaceda1cacd96f03ac4aff` |
| 112 | `6a0887c5a92761bf287f799b6c4c4d349f5110811166b3363007e11ab81aed19` | `3ef327d3364f5373cb31f6612f6e9fbccc00da397721104c71fd5f439ed49c4c` |

## combining

````json
"中文 **粗体** café é 👩‍💻 🧪.\n\n- 👨‍👩‍👧‍👦 Family\n- 🇨🇳 中文\n- x → y × z\n\n`foo_bar` &amp; ✅"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `6bde062b6d20fee25891469c8abbc42f3d8c42f9129f5fd1a5c7945389d15bf5` | `ee3c3bfee2df6a64f9de073c75085d5e05bb92546f6209434d32e52af9dd39bd` |
| 32 | `224e2d31b1aa8cbdcdaf65c341b0b68d542f07e0725c23afa53288543e29dd04` | `00522c86590dac7d6f94d881dbe20d379028ac8422b76472e7c8d65f62e75fae` |
| 44 | `4a3fe75fde5867cf4457bd659508da9d4a8c6f27d737b90cb5a62a46b871582c` | `94c7baace27344c93251569da992e4abcc6c75d9696ff8e6aedf5af04824680b` |
| 72 | `6a82bef422aadaeeb3525f65570bd53100007b4443fa08185c0b6855722cefa2` | `1a014d22c6cc9d39a26f48ceedb3fdaeadeab0a81894007ba6a19de1732413a3` |
| 112 | `cf7e9a24a43636330d5e8dafad187555d1fb7d33d273ce96dae8733ef643214c` | `87ade7b17623dd8de134db9205c26a61414f6d19d1e4eb6a82b7165ddd398f26` |

## listtable

````json
"1. First\n\n   | Name | Qty |\n   |---|---:|\n   | 中文 | 12 |\n   | item | 8 |\n\n2. Second\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `f204f80316ce3da2060f61ac92d2adbf5a8e4acd7379a525bb00fb5027583c0e` | `f204f80316ce3da2060f61ac92d2adbf5a8e4acd7379a525bb00fb5027583c0e` |
| 32 | `0bf777ff78bbd7e03d4b527f0cab0ec99790d0ad7c11cf72927ae19de8495920` | `25f004c56c4b3ada838d9241ba8f2b546cef8d33a23142d54870bf84560ddf9e` |
| 44 | `58d2d284f2663d076703bb5fdc369bfcfcff8fb510cf3e7b63bc66dea715dd07` | `50e1a5cd01bbc981e65797c31b699506dcf89abd80591554833beca9a9a166b9` |
| 72 | `02605c69b7c6c5f97f06bfece495845a927cdcdfa3de824957d177b8473795a4` | `6713a63a2f5ce94509727860a3e857d0d4f4087097a50199eac9305007d6ca1a` |
| 112 | `c92df8663c7b89d7b3c9f8792104160b57228679fcbdf26744708a7f49692237` | `55c96c65333509ed202002344651e5facebd3f382b30534e8c8e3c4149e289b7` |

## indent

````json
"Before\n\n    left()\n    next()\n      inside()\n\n    end()\n\nAfter"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `c58df12db6ec842faba58bba2c3b8de5e0c84ce0f7b86720aad04549a3edc7c0` | `a266aa292e4ad220c2f7c67ea57df5e4fc3f11158c70f97e83edd5ac54ce51c6` |
| 32 | `727f60d0561c0f2ed274eaba4617e571fa634dccefc25b81e7cd57dc661bd29a` | `e4e7192ccf37b80d4bde44d77a164c3bf567c3b9c5ad2634f622fae613b2ff5e` |
| 44 | `afe3bf5fd497ff0658efb7598a756bbc9fe05ca4e0e4033831c7b527c32b1863` | `bb7c0c4ef5d32cb79ca35ec59e2d24b7f36cc9a17f5247ba44e519f93e7d1f38` |
| 72 | `2461cf891aa5ae8fd31f0ee20ac027c32307f46fa29845292b7fc22d5f2d4b82` | `7b68962328c8650620089b474740b58a0ac8a4116b29588cc98fd14c0c862511` |
| 112 | `fe18fe68bab7283aaffd15284c5c5fc5d857fa7b51955cbc211a4bcf5521117a` | `1db4026049a2b9a224dd3d4563f21311d973726818985f8696464cda30599170` |

## listindent

````json
"1. Intro\n\n       left()\n       next()\n         inside()\n\n2. End"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `a813664d9ec53f22c59b102fff1235e9623c851f6c28f7c24dd4a8994158310c` | `c131555211960afb0f3a1f8d826ccde9bfb1b8f949fc3e35eb38da221535fa58` |
| 32 | `2fa4f54b94a3f1fb0194d25eb1fd4bea71d212bbcae62a2cd033167f2abd2b69` | `ca863d2685e62b76b6642afb5cede6c890877ce09a415ca1e925f06232653e45` |
| 44 | `0369ba3238c19b782de141e11286ccf124458ddded01fac367749a5e05280862` | `0fa83fa4f5e0c93cf80a59926ea2a23ceb596d7fcc4029d309150834abaf68e7` |
| 72 | `a0c233320a81ee0de0b118b9de1c80125195ebf1c9d42bf0e7d40d5619236207` | `5c878a279016c8b0e4ee0cba5fa43b32de2c2fb7275ff6314a7d7c91fe5fcdde` |
| 112 | `a96fc8fba6ca27bc697dca438b3dd8bf089234eb977cab2f8a02026aad2344ac` | `afe45ec937cb4597cc48e7fb4754b7a6d1fa8f2cf4aeb1d393e24881313a861c` |

## plainfence

````json
"Intro\n\n   ```\n   left()\n   next()\n     inside()\n   ```\n\nEnd"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `1041dd5362246b60cb18ca60fa73c9024951e3bcba9a26397a289f2b81a3b123` | `a2d07738839ba3de4d835fa8843d5607b2f92240aff72292ddb4b00845d9a445` |
| 32 | `caab4b5f3accb8d51ba038f431df0600a0e276c440d6e00ca7fb8ce796487c15` | `33780921949d90c37392394fca7caa226c45f32cf10cc2008f1e7c43a84fd36f` |
| 44 | `20e60d9a987df0b88cec51b364af10da3231eb61295e84bc99799a8c312fc76d` | `d7fa9fa50f8a6b88ba371522411a48d8df75734c04927e450ba4e73cf9ef38c6` |
| 72 | `3492583fb22296971a78b222d0410443f16b18e319ba9251bc790cfa90ef953c` | `1610244b362397553f20002f992f306cc45af3773629503bcd3ab4237e88f073` |
| 112 | `e320c442017fca20efe7870491c68d3a69db1bc04f54932e5feca67cc66b2a4c` | `5028a09f5082cac5937b5faea0a20a94acde3e9fbe2b522ef7776ab84d0c13b0` |

## listfence

````json
"1. Intro\n\n   ```\n   left()\n   next()\n     inside()\n   ```\n\n2. End"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `a813664d9ec53f22c59b102fff1235e9623c851f6c28f7c24dd4a8994158310c` | `7917e80a11375fbdd024e99a822a5e38d2d7493ed5157f9b59b59e89baf16ec7` |
| 32 | `2fa4f54b94a3f1fb0194d25eb1fd4bea71d212bbcae62a2cd033167f2abd2b69` | `ad7561d051bcf3cd7c1c8dd53aee8568d2af3d529e0d8f41bdb013ab90cb4e3b` |
| 44 | `d2c4943f83744de220650ee5449cbddd04d89c0111727ee9d3fa304f5becbcbf` | `bd4b0198480fe9d6df310fee77a11b5b8c12e22b484b463d4b7974f68b3ef2b9` |
| 72 | `14ecd5371708ab3f62232a8eb0e4b608dc09423e7a2aa07e4f0e1af3586f32d6` | `b0b52ff56676ec0be35755c6c410cb98f5820ba4d7060921fdfb26d89264d9af` |
| 112 | `21c8fd4bc27c30f3528970c21878d762382e39593ed822419990df8e389ab564` | `779737340cf58b4cb31802289774f5efec8e2f0582e29286f7a5317ab412ea43` |
