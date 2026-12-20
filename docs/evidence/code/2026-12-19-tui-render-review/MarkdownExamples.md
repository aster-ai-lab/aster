# Markdown parser and terminal examples

R147 used `crates/terminal/crates/codegen/aster-markdown/src/parse.rs` at SHA-256 `3e4aea1c4d2207972c3bcf3d73717b434f1e6d9f2e622f6507347d8d927c9110`.

The temporary diagnostic build recorded each match arm during a one-shot
pretty render with the default style, no syntax engine and table width 64.
For shared patterns the actual matched tag distinguishes the alternatives.
Counts refer to those runs only. The separate PTY sessions used paired
CLI builds 612d152c and 51d68804. They do not establish the internal
call count for either executable. The examples below omit the blank line
and ENDMARK added by the PTY fixture.

| Source | Handler | Pattern | Input and hits |
|---|---|---|---|
| 709 | `on_event` | `Tag::Heading` | [heading](#heading) × 10 |
| 713 | `on_event` | `Tag::Emphasis` | [heading](#heading) × 1, [inline](#inline) × 1, [links](#links) × 2, [notes](#notes) × 1 |
| 714 | `on_event` | `Tag::Strong` | [heading](#heading) × 1, [inline](#inline) × 2, [links](#links) × 1, [quote](#quote) × 1, [table](#table) × 1, [math](#math) × 1, [notes](#notes) × 1, [combining](#combining) × 1 |
| 715 | `on_event` | `Tag::Strikethrough` | [heading](#heading) × 1, [inline](#inline) × 1 |
| 716 | `on_event` | `Tag::Link` | [links](#links) × 5, [table](#table) × 1 |
| 716 | `on_event` | `Tag::Image` | [links](#links) × 2 |
| 717 | `on_event` | `Tag::CodeBlock` | [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [quotecode](#quotecode) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 730 | `on_event` | `Tag::CodeBlock` | [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [quotecode](#quotecode) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 744 | `on_event` | `Event::Start` | [heading](#heading) × 11, [inline](#inline) × 5, [links](#links) × 9, [quote](#quote) × 10, [ordered](#ordered) × 10, [table](#table) × 20, [quotetable](#quotetable) × 14, [code](#code) × 4, [math](#math) × 6, [html](#html) × 3, [notes](#notes) × 8, [alert](#alert) × 10, [listcode](#listcode) × 7, [combining](#combining) × 7, [listtable](#listtable) × 16, [indent](#indent) × 3, [quotecode](#quotecode) × 4, [listindent](#listindent) × 6, [plainfence](#plainfence) × 3, [listfence](#listfence) × 6 |
| 745 | `on_event` | `Event::End` | [heading](#heading) × 11, [inline](#inline) × 5, [links](#links) × 9, [quote](#quote) × 10, [ordered](#ordered) × 10, [table](#table) × 20, [quotetable](#quotetable) × 14, [code](#code) × 4, [math](#math) × 6, [html](#html) × 3, [notes](#notes) × 8, [alert](#alert) × 10, [listcode](#listcode) × 7, [combining](#combining) × 7, [listtable](#listtable) × 16, [indent](#indent) × 3, [quotecode](#quotecode) × 4, [listindent](#listindent) × 6, [plainfence](#plainfence) × 3, [listfence](#listfence) × 6 |
| 746 | `on_event` | `Event::Text` | [heading](#heading) × 11, [inline](#inline) × 10, [links](#links) × 9, [quote](#quote) × 7, [ordered](#ordered) × 6, [table](#table) × 12, [quotetable](#quotetable) × 9, [code](#code) × 4, [math](#math) × 6, [html](#html) × 6, [notes](#notes) × 11, [alert](#alert) × 5, [listcode](#listcode) × 5, [combining](#combining) × 7, [listtable](#listtable) × 9, [indent](#indent) × 3, [quotecode](#quotecode) × 3, [listindent](#listindent) × 3, [plainfence](#plainfence) × 3, [listfence](#listfence) × 3 |
| 875 | `on_event` | `Event::Code` | [heading](#heading) × 1, [inline](#inline) × 1, [table](#table) × 1, [combining](#combining) × 1 |
| 885 | `on_event` | `Event::InlineMath` | [math](#math) × 3 |
| 921 | `on_event` | `Event::SoftBreak` | [inline](#inline) × 1, [links](#links) × 1 |
| 944 | `on_event` | `Event::HardBreak` | [inline](#inline) × 2, [listcode](#listcode) × 1 |
| 952 | `on_event` | `Event::Html` | [html](#html) × 3 |
| 957 | `on_event` | `Event::InlineHtml` | [html](#html) × 5 |
| 987 | `on_event` | `Event::DisplayMath` | [math](#math) × 1 |
| 1028 | `on_event` | `Event::FootnoteReference` | [notes](#notes) × 3 |
| 1035 | `on_event` | `Event::Rule` | [inline](#inline) × 1 |
| 1059 | `on_event` | `Event::TaskListMarker` | [quote](#quote) × 2, [listcode](#listcode) × 2 |
| 1213 | `on_start` | `Tag::BlockQuote` | [quote](#quote) × 2, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5, [quotecode](#quotecode) × 1 |
| 1213 | `on_start` | `Tag::List` | [quote](#quote) × 1, [ordered](#ordered) × 2, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1213 | `on_start` | `Tag::Item` | [quote](#quote) × 2, [ordered](#ordered) × 4, [listcode](#listcode) × 2, [combining](#combining) × 3, [listtable](#listtable) × 2, [listindent](#listindent) × 2, [listfence](#listfence) × 2 |
| 1213 | `on_start` | `Tag::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1224 | `on_start` | `Tag::Paragraph` | [heading](#heading) × 1, [inline](#inline) × 2, [links](#links) × 2, [quote](#quote) × 4, [ordered](#ordered) × 4, [table](#table) × 1, [quotetable](#quotetable) × 3, [code](#code) × 2, [math](#math) × 4, [html](#html) × 2, [notes](#notes) × 4, [alert](#alert) × 5, [listcode](#listcode) × 3, [combining](#combining) × 2, [listtable](#listtable) × 3, [indent](#indent) × 2, [quotecode](#quotecode) × 2, [listindent](#listindent) × 2, [plainfence](#plainfence) × 2, [listfence](#listfence) × 2 |
| 1225 | `on_start` | `Tag::FootnoteDefinition` | [notes](#notes) × 2 |
| 1229 | `on_start` | `Tag::Heading` | [heading](#heading) × 7 |
| 1274 | `on_start` | `Tag::BlockQuote` | [quote](#quote) × 2, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5, [quotecode](#quotecode) × 1 |
| 1320 | `on_start` | `Tag::CodeBlock` | [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [quotecode](#quotecode) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 1385 | `on_start` | `Tag::HtmlBlock` | [html](#html) × 1 |
| 1391 | `on_start` | `Tag::List` | [quote](#quote) × 1, [ordered](#ordered) × 2, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1392 | `on_start` | `Tag::Item` | [quote](#quote) × 2, [ordered](#ordered) × 4, [listcode](#listcode) × 2, [combining](#combining) × 3, [listtable](#listtable) × 2, [listindent](#listindent) × 2, [listfence](#listfence) × 2 |
| 1427 | `on_start` | `Tag::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1431 | `on_start` | `Tag::TableHead` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1437 | `on_start` | `Tag::TableRow` | [table](#table) × 3, [quotetable](#quotetable) × 2, [listtable](#listtable) × 2 |
| 1443 | `on_start` | `Tag::TableCell` | [table](#table) × 12, [quotetable](#quotetable) × 6, [listtable](#listtable) × 6 |
| 1450 | `on_start` | `Tag::Emphasis` | [heading](#heading) × 1, [inline](#inline) × 1, [links](#links) × 2, [notes](#notes) × 1 |
| 1456 | `on_start` | `Tag::Strong` | [heading](#heading) × 1, [inline](#inline) × 1, [links](#links) × 1, [quote](#quote) × 1, [table](#table) × 1, [math](#math) × 1, [notes](#notes) × 1, [combining](#combining) × 1 |
| 1462 | `on_start` | `Tag::Strikethrough` | [heading](#heading) × 1, [inline](#inline) × 1 |
| 1468 | `on_start` | `Tag::Link` | [links](#links) × 3, [table](#table) × 1 |
| 1468 | `on_start` | `Tag::Image` | [links](#links) × 1 |
| 1632 | `on_end` | `TagEnd::Emphasis` | [heading](#heading) × 1, [inline](#inline) × 1, [links](#links) × 2, [notes](#notes) × 1 |
| 1639 | `on_end` | `TagEnd::Strong` | [heading](#heading) × 1, [inline](#inline) × 1, [links](#links) × 1, [quote](#quote) × 1, [table](#table) × 1, [math](#math) × 1, [notes](#notes) × 1, [combining](#combining) × 1 |
| 1646 | `on_end` | `TagEnd::Strikethrough` | [heading](#heading) × 1, [inline](#inline) × 1 |
| 1652 | `on_end` | `TagEnd::CodeBlock` | [code](#code) × 2, [listcode](#listcode) × 1, [indent](#indent) × 1, [quotecode](#quotecode) × 1, [listindent](#listindent) × 1, [plainfence](#plainfence) × 1, [listfence](#listfence) × 1 |
| 1670 | `on_end` | `TagEnd::Link` | [links](#links) × 3, [table](#table) × 1 |
| 1670 | `on_end` | `TagEnd::Image` | [links](#links) × 1 |
| 1677 | `on_end` | `TagEnd::TableCell` | [table](#table) × 12, [quotetable](#quotetable) × 6, [listtable](#listtable) × 6 |
| 1692 | `on_end` | `TagEnd::TableRow` | [table](#table) × 3, [quotetable](#quotetable) × 2, [listtable](#listtable) × 2 |
| 1702 | `on_end` | `TagEnd::TableHead` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1710 | `on_end` | `TagEnd::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1780 | `on_end` | `TagEnd::BlockQuote` | [quote](#quote) × 2, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5, [quotecode](#quotecode) × 1 |
| 1780 | `on_end` | `TagEnd::List` | [quote](#quote) × 1, [ordered](#ordered) × 2, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1780 | `on_end` | `TagEnd::Item` | [quote](#quote) × 2, [ordered](#ordered) × 4, [listcode](#listcode) × 2, [combining](#combining) × 3, [listtable](#listtable) × 2, [listindent](#listindent) × 2, [listfence](#listfence) × 2 |
| 1780 | `on_end` | `TagEnd::Table` | [table](#table) × 1, [quotetable](#quotetable) × 1, [listtable](#listtable) × 1 |
| 1796 | `on_end` | `TagEnd::Paragraph` | [heading](#heading) × 1, [inline](#inline) × 2, [links](#links) × 2, [quote](#quote) × 1, [ordered](#ordered) × 1, [table](#table) × 1, [quotetable](#quotetable) × 1, [code](#code) × 2, [math](#math) × 3, [html](#html) × 2, [notes](#notes) × 4, [listcode](#listcode) × 1, [combining](#combining) × 2, [listtable](#listtable) × 1, [indent](#indent) × 2, [quotecode](#quotecode) × 1, [plainfence](#plainfence) × 2 |
| 1797 | `on_end` | `TagEnd::Heading` | [heading](#heading) × 7 |
| 1798 | `on_end` | `TagEnd::CodeBlock` | [code](#code) × 2, [indent](#indent) × 1, [plainfence](#plainfence) × 1 |
| 1799 | `on_end` | `TagEnd::BlockQuote` | [quote](#quote) × 1, [quotetable](#quotetable) × 1, [math](#math) × 1, [alert](#alert) × 5, [quotecode](#quotecode) × 1 |
| 1800 | `on_end` | `TagEnd::List` | [ordered](#ordered) × 1, [listcode](#listcode) × 1, [combining](#combining) × 1, [listtable](#listtable) × 1, [listindent](#listindent) × 1, [listfence](#listfence) × 1 |
| 1801 | `on_end` | `TagEnd::Table` | [table](#table) × 1 |
| 1802 | `on_end` | `TagEnd::HtmlBlock` | [html](#html) × 1 |

## heading

````json
"# Title **strong**\n## Sub *italic*\n### Three ~~old~~\n#### Four §4\n##### Five `code`\n###### Six 中文\nBody follows.\n\nSetext\n------"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `e14a085dc8380048491dfd2d5c2464ae144b0f354c80545fc54baa89a2defc9a` | `77541c0a952a3f0cc2bd884f1a3a72135d68a3f2681b65cc063f2c52941fc9df` |
| 32 | `2d67b4e6559eaaf5abdf432ab53370a36db89f0378d0a7f0aba56d4a9fe8892b` | `c0a0495c9ca4baf3487f916fefc9dc223f35b175972c1b039277abbd21a4ce65` |
| 44 | `f5eca7906383cae1670d8050fa6ca648bcc02fc39a2d440d404d86bb912bf6ec` | `4172cbee07c549ff33596d9758969139b6ae8140003dbb7bb4ac0acf7e4491e2` |
| 72 | `721e847a9b3b798276d06f0bd7180f2d19dbae21b76d9eb29b82251d2ae44644` | `24807f439ca3b8554f4e60a8394b5fe528af26d0ea27dd7beef705bb38ca3da5` |
| 112 | `af847e6dbf554fc186c58976b21941db3cf3fbab072835ef7afab76687407262` | `0326426aca241e2613c42a256751f9e92be2a2771e8982ec01fe6205f15319d9` |

## inline

````json
"One **bold and *inner***.\nTwo ~~old~~ ~single~.  \nThree `a < b`\\\nFour &amp; 2 < 3.\n\n---\n\nTail."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `9545d3d396ee0ae53385658a413fd9794f8c0b5e189ccac9d74d87e42ba80aa6` | `66dc83b63438a4aa7a891138c53c401e4c7feda619f2cda236c559226ba37d67` |
| 32 | `1469cb7d17402e9482a7afba86ae1f408a174a6f244c74d37c465132ddadaf12` | `c32f26f9db29d2c3bb4d1fec0c209b669d03e8bb5f1a299f871b8fc7559fbb51` |
| 44 | `3fea3c791349d44d6f5fbcb26f165c1cd6bccd5dfbd72d321f2cbe548b5b9977` | `0934199a54eb43541653aee7216b3e21337a3ef07f0d6dde1deb271084bbd570` |
| 72 | `7fa4b4f7d2ac67c1d84ca71d625c666deff816a56c8e4cd62e4c9e6ca5c3683f` | `b56ab69c28fc9cf5125414ec4922c76553472af344d209641271726709bff0f2` |
| 112 | `f8795f5c9958a8eca601cbbebc039d1edec0a85d2e5f37ff6fa52775e7d82d30` | `294b3817776a9d8597c754c577509a71894cfa99717bec4fcabf6e2e53fbe4ce` |

## links

````json
"[**指南** and *docs*](https://example.org/a?x=1 \"guide\")\n![Figure *one*](image.png \"title\")\n\n[ref][id] <https://example.org>.\n\n[id]: https://example.org/doc"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `575f4f50fa7184e01d195d3c2fbf689b60f0e0162e5526d3835a48ce77778712` | `5a59f10f7c885b284952e376cc3aae86d88829eebd67818fd5940c4c3e525827` |
| 32 | `a22ab4b72c3108a228bc3c9cc677dfd2abb2d9aa5d89e8953072b47780bd4c75` | `6077760d74a588b8fab735c2abc7bd793d0d2d8b7429b7b25febb4fd69082ae1` |
| 44 | `7c9b7a218441cae345b1111755585389cd3fd6414d9127f839a6fb6d4edcf53f` | `5f0bec4192486a1a3e26fda1a57f0486bdf77b53028d9df66a6e6fb24caf0520` |
| 72 | `467a05f1657b00ccb4798c6200bc89f8db111c09e674491305561385134ec3e4` | `b033230176239004a3b9315c278045aff62242c781ac569ab547d44c1f287951` |
| 112 | `7595aec64e2f65958fd58b658ecbf6a523cea1469d248272b4a32726d8319919` | `07702e93be3275c723ce07695b23584fcb4d017f36d20f75ec95413189ca942f` |

## quote

````json
"> Outer\n>\n> > Inner **深**\n> >\n> > - [ ] todo\n> > - [x] done\n>\n> Back.\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `c0a0c078a8ffedf0c6a7782cc9a2778d6728061a50739a78a0fcbde77a5c657c` | `ca2e1680316fa29799e8b243689cd9d171421399dcf3141501e0b4d0c668ef20` |
| 32 | `dc61e592075bc283c74d0d6e3f919d9e7a8e6d3d15ceefd738c453fe754266e8` | `78b4eb31e37584ef349429594d23dcf1f33e57843df60648bdb4c83f9cf5a022` |
| 44 | `9a115c1fff99e9ac868d3a60bb96eec5601c555c9e85e0c011f937b3e58314e6` | `39582159c8c68b52ba5997fe5e61ade74a75e9d3497eed6ea0e5b23357a21145` |
| 72 | `55b5a12952b6227c87a8130ca000654904997d79af69b09ad79a865fbb6d35a5` | `022c6bb6d629ca5e3366f5df4fe8fd7667e62b31dcbb5e1a4b968b989a1dc291` |
| 112 | `347a09c6fafe703e70269194edb3e61a201e5149a5920746b9a607118a4e4bf6` | `2c21a69244b978e70d71e675d0322b7d84c1088fec4cb1e7bf9601fcaf0f5d89` |

## ordered

````json
"9. First item\n\n   Second paragraph inside.\n\n   - 子项 alpha\n   - 子项 beta\n10. Last item\n\nAfter list."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `2021a234fc01db42914e9145b20ededddde0f90576cb28ab71b8707f0c72e953` | `c900280377f110f625d8b63c533a230701ab840eefb4ee2260211ddd0e737117` |
| 32 | `c4a4fb4aebe0c4b4ab0dd7b5648f71e31fc0afdd02cedb07c453a417caefe2a6` | `658976867279aec2c8ee1fd9be0d91b587be8c9081c9b101a3e9889b67ca874e` |
| 44 | `4e4bae130597543e1f0fc59830ec4baab2167c7221d737e37c1fbee948759c26` | `17e4b26d4fc98cff4f9db12ff2dc7a854ee29934fc09bf8b5b3ee74acdd0cac4` |
| 72 | `485fae08c9c2fb15beb1a8700e264c25f96d893d5af1febe17f854369b1f26db` | `b3c02682fe30dbdf9588378b0d649864718a1c8a63e69e55ecb60cd50d9d6e2c` |
| 112 | `066eedfe3e6dd7ddf9e465d33424786ec54f33933242f6c1795c25abfab1407c` | `126335fe8a2df7933cba0517e949e1ecc3c4fd6e0ad3d48e5421ea637f43cbf1` |

## table

````json
"| ID | Label | Ratio |\n|:--|:--:|--:|\n| 7 | **审查** | 12% |\n| 24 | `x\\|y` | 3% |\n| ３０ | [docs](https://example.org) | 77% |\n\nAfter table."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `800f383d42172ad69a59b2f5e411cf8862266062671732d27090628044c90dd8` | `61de1622af9ad1d9fe67a3c49ddc5d467178b5c8c182af5278b066708a4e4160` |
| 32 | `534eceee4ba8e84900d15ddef6b7eda9e4078fdc2e577b518e570a2a0652fe75` | `d6e6f0f4b40b32ad881f2ecf363c2de01c9c876429ad534efca82c9c0f4fdaac` |
| 44 | `dabaac25d5eeea2fa16421c2e0a3ad11bdd0ea29703f9f0e32eef69e89ed5214` | `1b20485a2f73f05121ed10e48cc9397b9cc2b089bb6e84b0ae5ac83d4f2baf21` |
| 72 | `3297dc42d40e89a50e2b0a8167090ddb52a91144c3211f1ed12ff85c5a47fd8e` | `cfb33ab34a7806e1e51cd6f1407a2b4aacc25a4fd5696d782661942182658b1b` |
| 112 | `ad95fd9a1eb3fdfc14477368e8b6ae533f9e7874b54f426130d0344c49b3c88b` | `e1d78d5b3395194693e0ebdd6bd70c554a30c480cd370c35efe84f3509255ce2` |

## quotetable

````json
"> Caption\n>\n> | Left | Right |\n> |:---|---:|\n> | 中文 | OK |\n> | more | 12 |\n>\n> Source\n\nOutside"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `7e0f67dd80f7945bc50528b37a13f900e223d836c4d3476f1be3c69a24072199` | `3f07954b4b0de091fc79cfaf48f122064b3d41dd4a2592ddd0d3de7033225438` |
| 32 | `2646e6a9be8c506bfe8ea462ea2235f76a2e446b40731bb1ea11cd764fb83592` | `cbb26550767cbb29778a1038ab8db7ef0acf3f1fd37cd71a7b75eeb5021a57d7` |
| 44 | `09eb74ec44af9c3d9bf22a36bf804b2211337b0dd40dfcad39cefb3cf2d3bd9f` | `19cfddf039ec7c18f3c356ca86a9f8546ada44869be54b66329448e9d504048f` |
| 72 | `7c2bd2c80c77bbb9374199c060ea63840e3d71e39b942ab2b1a8904c4c1c1f51` | `baa3294f1d449f16673178e6454ef639beed17c1ce96bc4ca38a1815697018fa` |
| 112 | `915e026d19aaa6cf17c82c371dcc9ef397f5c18a0ec265dfe3c477124971c853` | `9ca036b657447462431cfa9a44ff0b7c07c10b45092e0ac8b8764e44db28af6e` |

## code

````json
"Before code\n\n```rust\nfn main() {\n    println!(\"你好\");\n}\n```\n\n    let x = 4;\n    let y = 5;\n\nAfter code."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `0c329ee0361a59fd1702ba43713eec86ca129286827e59d56af55f146cf21c3c` | `84558b9cad6f2cc45c0046cfee7668aa7c6aae6e0b47aee1762c585b5da56ae1` |
| 32 | `67e00c5226d165fa715b43eb813f114a05d4adbc1d222282defc354680b3088a` | `b2e813c703c439352a01db8498642aae0574ab0f9ae0ba643dc18f045f8695f6` |
| 44 | `e5002f364b26defddfed1ef5b59c561a7586940be3cfc985be8ea368f77f41ea` | `aa445e167d74ec9ff8a441774cffb4fc4b028fa03856d7b66eb80ac1a0807930` |
| 72 | `1733bb3122acd866dab48072770b61a155e7cb6e23b3b1d7fdb05b076cbc979e` | `549028abc8c4bd8c152b53f38361652e1f64cda015ffea63b8e4bfe3133ae128` |
| 112 | `4a2698bf2a1d270527acc4817eb5dc8daddb99c79ea7dbd7bb3d53e4718e8a5a` | `642c7acb0f9617497dcf565fbb1dac31dbe3758749045e4c5f03b307643b1bc2` |

## math

````json
"Rate $x^2+y^2$ and $\\alpha$.\n\n$$\\frac{a+b}{c}$$\n\n> $\\sqrt{x}$ and **bold**\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `a164af38efcfeda9520b6d8806c98598bbe34014d2d64e5151a4197d7f412dec` | `1ed2bb292064afe01f3781bbd64cf0c9fea474b63c1af1accfd3fa6eff62f962` |
| 32 | `ccedf47cb87e69cdf4816a60b12a6f9b6a9e7eeaf393f0c14ab674876bc8bab4` | `7082fb864417ec47d4c088d3f0fb1bcede3a7f2a2e8c6e7a9cd32befb41fe1b6` |
| 44 | `737b426649d9f3bf2cca3f50ec42c89d864e5d1f5040f609058de58b9eae8ddb` | `8d64896da559f0a9fe4da73b549e042c1b31ee5e95c738afae8758f63fa06ba2` |
| 72 | `c6d2d4f020dcbc5e22d4a3ba98c809679b38a237c32418fef6b907fda4119167` | `8f8e5d7c27d290bfd63175ea689a2c45de0817c6add115f13e06f50248ebc6b4` |
| 112 | `954745acdaa967dfbfba1195ec647516d0bdc968e0a9a37d2783190d237ba9a9` | `1fc2c79477ea575645762827ef5e5a5243d8ee8028643671b0087faf31ffcce3` |

## html

````json
"Text <kbd>Ctrl</kbd><br>line <b>next</b>.\n\n<div>\nBlock content\n</div>\n\nAfter HTML."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `943651801367bb7d35406784c3eb3a1b94d4401b17093772f2f379880719d2af` | `70c4986880b96befd97bd3218fbb5594284646821caaf24d6ee9b6ab6e307137` |
| 32 | `6e67ba64e0887445eecdf80770c4e80392a0b7423983c0cbba7a7c00d3423719` | `cb7c152e33483e10fb2404b96c99b11138d380c4281247b1725714551b5d6f80` |
| 44 | `e962441bc3e82b036c239321bd9d0cb7423a9169369ebfcb77bc5106c01eeaef` | `f77e38248ae94c2160587030da5397d49bfc7a801aa0a8f7bfedb755faf7bf63` |
| 72 | `3dfb81c9f36d7a47bfb851626f7993a217e4ebf9679e8c0963f76cb7bf3ae237` | `03bb5daece8f1577b7259d102c7912c9bfd0de643c9cd2d69e23de4f142e1d76` |
| 112 | `dab66c12bd48cd443dbe0c2903f2ca4997a4c07a923c206d843bb00b3da58025` | `25411c7a57bb429fd2db40afb87eee6380a33f167746161c56a7e41d26f64bd8` |

## notes

````json
"A note[^a] and again[^a].\n\nSecond[^2].\n\n[^a]: Footnote *one*.\n[^2]: Footnote **two**."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `1c5f60200ee740ef12124b4bb9dddcc2331ea4c9ceba7f7d07d93e29b732ca54` | `a71df933a4d2a0eaf952e838157ebb3c7f9cec064a7532863f1bc83ecfc5be55` |
| 32 | `891011a0dce40ea480d69a6270375c2c2a6fa3a9eccca0b8bc712e2c29a5af5d` | `7c2b1a1728541d070d559c09699de223fcb6fa6776fb45848cab9a39e608107c` |
| 44 | `0c9d38e651b858cbb31a80c951eb115fe66b05072df559ac6fdb76855ac43491` | `1c88be6570e8383ef0475f43f6756f326eac47130fa0be7a953342aba6e73add` |
| 72 | `a55db26ea1df6bc1aa603b99996ec0de5668c00572f3ffbd93c47d79832f225f` | `1a49f1a2ee78d53695def84cdf090309c6ede337c41e3e85686cd3ab55c7517a` |
| 112 | `3f4ecc2dc7dead823a8c87a4a021de3731660be24ee3045224c2937f88c9140a` | `cf1e12d5dc720be6f9e9ddd120eca3dd020aeb7cbec81ad0cd1b5d98ff8839e0` |

## alert

````json
"> [!NOTE]\n> Note text\n\n> [!TIP]\n> Tip text\n\n> [!IMPORTANT]\n> Important text\n\n> [!WARNING]\n> Warning text\n\n> [!CAUTION]\n> Caution text"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `266a9032936429db7406c555efe59be13135ed0f9eaf12dd59a0f0cc29e715ed` | `857cc2a4f17c0b2579da92afad38f5eb5334721005eb12bab05aa23835f26f1f` |
| 32 | `e1091479352ad1d2493ebd748217fc453ae0bba938d7961f388dd38f7f682d44` | `6a2db2029457bce0306060bb8eb4cc4e10cc157c9a32f542472540112b299ff3` |
| 44 | `216fd304239531191b718292f2a6009365fa5310ff2a51778007512a4ac9d27e` | `f8527725d9f92ce76f8b4239c6a181b606e93c01bb616f7102ea7a900d31548e` |
| 72 | `973ec8a29b29582a0e6f4a659a7f36e88a25e7fd677301dba99c07c230767519` | `8cf63478206ee83944cc458dcaa6222da254ecd014c68a8eb9999368b7530f1e` |
| 112 | `1ea6f0a2cce6cc145f958d5d1102b5bb945cc8848be730a6dc635898a6a0f2d4` | `3343aa945c493bec8e00ed8f062a45231ec22f9e5dee9a385563b590086b7240` |

## listcode

````json
"- [x] Executed\n\n  ```sh\n  echo ok\n  ```\n\n- [ ] Pending  \n  更多信息\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `556f9264d529f673231d4eb8e6f0a2dfd552278b8c17d4a8edc99b99ba1f2fab` | `dba9318689f0b1c18f6853c81ed2180768e3aaf04ed6f4292c0b834a7ec249c2` |
| 32 | `c219f7059bc1586633e0b8ebce1c4f10749033b78da1394d2ff6bdb1ec6ca4ea` | `0aa26ca75c62a533c7fd37baa8030fb853e4f6b9c9ff41a9c0ab866a3b63c899` |
| 44 | `ea4c87bf275fa3ace30603220499f06c08c73f016ba54bd2f76c685a01234995` | `0e0fd1224de0157ce25467e5ab30014153aab0111f441bbb512be3bdc24dcb05` |
| 72 | `feb5b75f7c6f11cf01218007ff5735b0041571273e6fecb00e827658ffc1a637` | `dc1a8010eb859c7b67ccbbab8ba9a7ca753cb6403697bac7fd926772532fff0d` |
| 112 | `61f870e145a851cddddfe21f1ea7d465dee6b252b262e096d9a78e1d171b16bc` | `6a0887c5a92761bf287f799b6c4c4d349f5110811166b3363007e11ab81aed19` |

## combining

````json
"中文 **粗体** café é 👩‍💻 🧪.\n\n- 👨‍👩‍👧‍👦 Family\n- 🇨🇳 中文\n- x → y × z\n\n`foo_bar` &amp; ✅"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `ee3c3bfee2df6a64f9de073c75085d5e05bb92546f6209434d32e52af9dd39bd` | `6bde062b6d20fee25891469c8abbc42f3d8c42f9129f5fd1a5c7945389d15bf5` |
| 32 | `22166cd8724278bae0b215f4e8d7ca2644702253cc30f52e85122c3e55a784c0` | `224e2d31b1aa8cbdcdaf65c341b0b68d542f07e0725c23afa53288543e29dd04` |
| 44 | `85e4796c763b1cb7bff787c7c538b76cb4094d0fdea64a2a7ed074d145cd2f13` | `4a3fe75fde5867cf4457bd659508da9d4a8c6f27d737b90cb5a62a46b871582c` |
| 72 | `439ef9987294b07da3711fb02d1593f88fd351a8e442eabc6402efd4d0c0c4a0` | `6a82bef422aadaeeb3525f65570bd53100007b4443fa08185c0b6855722cefa2` |
| 112 | `2c5689287431e01d6628d54349fee5976f422fabcd61cac80de1c339c8c58245` | `cf7e9a24a43636330d5e8dafad187555d1fb7d33d273ce96dae8733ef643214c` |

## listtable

````json
"1. First\n\n   | Name | Qty |\n   |---|---:|\n   | 中文 | 12 |\n   | item | 8 |\n\n2. Second\n\nEnd."
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `947709e026fc3ff6d75b500889475725f2ad267bffc3eaf15f3a339068825e1a` | `f204f80316ce3da2060f61ac92d2adbf5a8e4acd7379a525bb00fb5027583c0e` |
| 32 | `a8a5322cfa322a35d25b9f40a9cdd03cea8695368195583aaeca2c2c53758a00` | `0bf777ff78bbd7e03d4b527f0cab0ec99790d0ad7c11cf72927ae19de8495920` |
| 44 | `7e0305a23000f453a779dc228b094cbb2383314ec920d7344e73fe82b7546d9e` | `58d2d284f2663d076703bb5fdc369bfcfcff8fb510cf3e7b63bc66dea715dd07` |
| 72 | `ca55fcff72d97a1b4f253fcaceab7a7cd099b3feb2511e217d7993d915b0b9ff` | `02605c69b7c6c5f97f06bfece495845a927cdcdfa3de824957d177b8473795a4` |
| 112 | `08fbd7ebe237c57dab36a620130d517aec4dab1a66328c577fc0aa9a2214376e` | `c92df8663c7b89d7b3c9f8792104160b57228679fcbdf26744708a7f49692237` |

## indent

````json
"Before\n\n    left()\n    next()\n      inside()\n\n    end()\n\nAfter"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `9ff5b39f2e3a4b96ec7c4908cebe9f5f158b03a0c3ef2ebb1bf6777e65bfaee5` | `c58df12db6ec842faba58bba2c3b8de5e0c84ce0f7b86720aad04549a3edc7c0` |
| 32 | `cb167e880880502554c7ba8a4bc4456efdd904dd21b426f98800a79aade87fc4` | `727f60d0561c0f2ed274eaba4617e571fa634dccefc25b81e7cd57dc661bd29a` |
| 44 | `ab3e32d65097307ac6ab99155703457efe2b3557ae5bca08f1518ce927181a15` | `afe3bf5fd497ff0658efb7598a756bbc9fe05ca4e0e4033831c7b527c32b1863` |
| 72 | `83cb41b225936d43a1173c7eb0f4091caa9cd7038f57c47037700e8af3fcc097` | `2461cf891aa5ae8fd31f0ee20ac027c32307f46fa29845292b7fc22d5f2d4b82` |
| 112 | `ebf6636d1c26a5597faff4d762b985b0ecae2c495cabf57eab204e8d9ee91c2f` | `fe18fe68bab7283aaffd15284c5c5fc5d857fa7b51955cbc211a4bcf5521117a` |

## quotecode

````json
"> Intro\n>\n>     left()\n>     next()\n>       inside()\n\nEnd"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `551d2877387cd8ab0e59f3178355635291a7ac6a0809726c464100de3e6adb56` | `c16fb6fc048949a56291819fb6e6baa3517984c979232421b8c23ed85d8f8fc3` |
| 32 | `ff4deba36a8217a6b06b6f6dddbf07e66a2642228570635ba54a70a0b53bc04d` | `9a17ed20cf2ab76207a9df99e8e1cb3ce8e875d12e90665cbc5b8bd4f5cba5fa` |
| 44 | `6a32bd6de1c8ff0cd0543a8724b54d51601a9124c5017428481e71d263ebed6e` | `bf64618bdc9d85cc03f3b1dc0e687e8e047f090f3637d62789beb8620493a04c` |
| 72 | `89103d12c2db956c8f876c3ee22150a14be2999e6cf4a68254199736f93cd4e5` | `df98caf87404e7314754671bea23cc4d282249bb13699a93a28b4628364863af` |
| 112 | `25f0efffa45f403ab43a9d9edec19ee1f8c3f596a84ab19cd933bf4a6f8b4795` | `eab5d9d65bac4010784687cc1732781bb52e5b5812223e7d448cfde34d7736da` |

## listindent

````json
"1. Intro\n\n       left()\n       next()\n         inside()\n\n2. End"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `600d58f04c5771901368b61a141d9d9cf062b1c318f3f1e51b8d0c8e392ae75f` | `a813664d9ec53f22c59b102fff1235e9623c851f6c28f7c24dd4a8994158310c` |
| 32 | `818ecc2a5cc8f93b8b27e9c90beeff6b85a3309706a183df3e685d00d61d11dd` | `2fa4f54b94a3f1fb0194d25eb1fd4bea71d212bbcae62a2cd033167f2abd2b69` |
| 44 | `5c75d03f8c2f7ae1f6e149a7fa0400483d429ad8a7f6013a5bd74d128671a6e4` | `0369ba3238c19b782de141e11286ccf124458ddded01fac367749a5e05280862` |
| 72 | `1a4e936a7e85bc809cb9844628535d3bfa54143892475f65c3d29b72a249e63f` | `a0c233320a81ee0de0b118b9de1c80125195ebf1c9d42bf0e7d40d5619236207` |
| 112 | `6c337bf1773db235fb49a53e4205d86e9edf0cea823b2248ee4abe8a40b10566` | `a96fc8fba6ca27bc697dca438b3dd8bf089234eb977cab2f8a02026aad2344ac` |

## plainfence

````json
"Intro\n\n   ```\n   left()\n   next()\n     inside()\n   ```\n\nEnd"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `d1d0d6feaa63c7080f9f1bc97e32e111002e12803aa56ab7a836a10bd4e7f2dd` | `1041dd5362246b60cb18ca60fa73c9024951e3bcba9a26397a289f2b81a3b123` |
| 32 | `1067cc3d96ab8da6159c3765dfbd88d1d972280926eba8f449782325e921474c` | `caab4b5f3accb8d51ba038f431df0600a0e276c440d6e00ca7fb8ce796487c15` |
| 44 | `ba662de9abd1113139b2fc762cef657686962e27aefe2f5e193c3f3e30cf00d9` | `20e60d9a987df0b88cec51b364af10da3231eb61295e84bc99799a8c312fc76d` |
| 72 | `091194cf20809d44a790587c5f3e7542616a294f8e5626dee2001b11b0e09fb7` | `3492583fb22296971a78b222d0410443f16b18e319ba9251bc790cfa90ef953c` |
| 112 | `5f6af335a897629f158b31b33a5467441d1a87bce3b7d085f81de6d45a9eb9e5` | `e320c442017fca20efe7870491c68d3a69db1bc04f54932e5feca67cc66b2a4c` |

## listfence

````json
"1. Intro\n\n   ```\n   left()\n   next()\n     inside()\n   ```\n\n2. End"
````

| Columns | Before PNG SHA-256 | After PNG SHA-256 |
|---|---|---|
| 24 | `4b13671327a024d26bbf280d78977cdcc84107316a5169aed8d3c753f36cec18` | `a813664d9ec53f22c59b102fff1235e9623c851f6c28f7c24dd4a8994158310c` |
| 32 | `080bcd9e8d7463802ba5a075b0fc2572a548dc2c0b1c2bb7b2a4d9f558555ec7` | `2fa4f54b94a3f1fb0194d25eb1fd4bea71d212bbcae62a2cd033167f2abd2b69` |
| 44 | `09989f699b3170a391cb5efc3826c5679bba908e9a64e0d114c3f268e64eca9a` | `d2c4943f83744de220650ee5449cbddd04d89c0111727ee9d3fa304f5becbcbf` |
| 72 | `86574bb28ab08f0c06463a9ceb8a150e79776f75a2d697c2776c587cf5edbb61` | `14ecd5371708ab3f62232a8eb0e4b608dc09423e7a2aa07e4f0e1af3586f32d6` |
| 112 | `61dd33bfe6d9cdce3f123cd57a2f9d39ed643ab785b2a857f0c8cc091c7e98dc` | `21c8fd4bc27c30f3528970c21878d762382e39593ed822419990df8e389ab564` |
