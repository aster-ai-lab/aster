"""Predeclared synthetic challenges and deterministic, arm-blind scoring.

Single-line answers only. No model-generated code is ever evaluated. Distinct
closed questions give a reproducible regression signal, not a human preference
study or a substitute for the repository's long-horizon qualification.
"""
import hashlib
import json
import re
import unicodedata


def tasks():
    suite = []

    def group(name, items, preamble="", zh=False):
        assert len(items) == 10, name
        for n, item in enumerate(items, 1):
            question, expected, *fixture = item
            instruction = ("只输出最终答案一行，不要解释或使用 Markdown。" if zh else
                           "Reply with just the answer on one line. No explanation or Markdown.")
            files = fixture[0] if fixture else {}
            constraints = ("Use the read tool on the given file. Do not edit or run commands." if files else
                           "不要调用工具。" if zh else "Use no tools.")
            prompt = "\n".join(filter(None, [preamble, question, constraints, instruction]))
            suite.append(dict(id=f"{name}-{n:02d}", category=name, prompt=prompt, files=files,
                              acceptable=expected if isinstance(expected, list) else [expected]))

    group("python", [
        ("print('abcdefgh'[1::3])", "beh"),
        ("print(sum(i*i for i in range(5) if i%2))", "10"),
        ("xs=[1,2]; ys=xs; xs+=[3]; print(len(ys))", "3"),
        ("print(len({True, 1, 1.0, '1'}))", "2"),
        ("print('a-b-c'.rsplit('-',1)[0])", "a-b"),
        ("print(''.join(sorted('dcaba', reverse=True)))", "dcbaa"),
        ("print(-11 // 4)", "-3"),
        ("print([f() for f in [lambda: i for i in range(4)]][-1])", "3"),
        ("print(len('你好'.encode('utf-8')))", "6"),
        ("print((lambda x,y=9: x-y)(y=4,x=10))", "6"),
    ], "What does this Python 3 snippet print?")

    group("javascript", [
        ("console.log(typeof null);", "object"),
        ("console.log(['a', 'b', 'c'].slice(-2).join(''));", "bc"),
        ("console.log('3' + 2 * 4);", "38"),
        ("console.log(0 ?? 99);", "0"),
        ("console.log([1, 2, 3].reduce((a,b)=>a*b,2));", "12"),
        ("console.log(new Set([1,1,'1',1]).size);", "2"),
        ("console.log(Object.is(NaN, NaN));", "true"),
        ("console.log([1, 20, 3, 11].sort().join(','));", "1,11,20,3"),
        ("console.log('💡'.length);", "2"),
        ("console.log(2 ** 3 ** 2);", "512"),
    ], "What single line does the following JavaScript log?")

    group("sql", [
        ("SELECT COUNT(v) FROM t", "3"),
        ("SELECT COUNT(DISTINCT v) FROM t", "2"),
        ("SELECT SUM(v) FROM t WHERE id < 4", "18"),
        ("SELECT COUNT(*) FROM t WHERE v != 9", "1"),
        ("SELECT id FROM t ORDER BY v DESC, id ASC LIMIT 1", "1"),
        ("SELECT MIN(COALESCE(v,0)) FROM t", "0"),
        ("SELECT MAX(id) FROM t WHERE v IS NULL", "2"),
        ("SELECT SUM(id) FROM t WHERE id BETWEEN 2 AND 4", "9"),
        ("SELECT COUNT(*) FROM t a JOIN t b ON a.v=b.v", "5"),
        ("SELECT COALESCE(SUM(v),42) FROM t WHERE id=0", "42"),
    ], "SQLite table t(id,v) contains (1,9), (2,NULL), (3,9), (4,3). Return the scalar result of this separate query.")

    group("complexity", [
        ("Access by integer index in a contiguous array.", "O(1)"),
        ("Binary search in a sorted array.", ["O(log n)", "O(log(n))"]),
        ("Copy all n elements into an independent array.", "O(n)"),
        ("For each i from 1 to n, print i a total of i times.", ["O(n^2)", "O(n²)"]),
        ("Standard merge sort of n items.", ["O(n log n)", "O(n log(n))"]),
        ("Depth first traversal of a tree with n nodes.", "O(n)"),
        ("Peek the smallest value in a binary min heap.", "O(1)"),
        ("Insert one element into a binary heap with spare capacity.", ["O(log n)", "O(log(n))"]),
        ("Test every ordered pair of n vertices for equality.", ["O(n^2)", "O(n²)"]),
        ("Summing n values twice in two successive passes.", "O(n)"),
    ], "Return the tight worst-case time complexity in Big O notation using n. Assume constant cost operations.")

    group("diagnostic", [
        ("int('3.2')", "ValueError"),
        ("[1,2][2]", "IndexError"),
        ("{'id': 42}['ID']", "KeyError"),
        ("1 + '1'", "TypeError"),
        ("3 % 0", "ZeroDivisionError"),
        ("None.upper()", "AttributeError"),
        ("next(iter([]))", "StopIteration"),
        ("bytes([255]).decode('utf-8')", "UnicodeDecodeError"),
        ("open('file-not-present', 'r')  # file and symlink do not exist", "FileNotFoundError"),
        ("assert 2 == 3  # regular interpreter without -O", "AssertionError"),
    ], "Give only the Python 3 exception class raised by this snippet.")

    group("bugfix", [
        ("Last valid index in a nonempty array of size n. A n, B n-1, C n+1", "B"),
        ("Test x is exactly zero in JavaScript. A x === 0, B x = 0, C !x", "A"),
        ("Python default for a fresh list per call, initialized inside if absent. A [], B list(), C None", "C"),
        ("Wait for every promise. A Promise.any, B Promise.all, C Promise.race", "B"),
        ("Only remove a known literal prefix in Python. A lstrip, B strip, C removeprefix", "C"),
        ("Keep input order while dropping duplicates of hashable IDs in Python 3.11. A list(dict.fromkeys(ids)), B sorted(set(ids)), C list(set(ids))", "A"),
        ("Match a literal dot with a regular expression. A ., B [a-z], C [.]", "C"),
        ("Integer division rounding down for all signed Python integers and nonzero divisor. A int(x/y), B x//y, C x%y", "B"),
        ("Combine path components portably in Node.js. A path.join, B array.toString, C a + ':' + b", "A"),
        ("Represent an absent SQL value in an IS check. A '', B NULL, C 0", "B"),
    ], "Select the correct repair. Return a single capital letter A, B or C.")

    group("json", [
        ('{"a":{"name":"Fir"},"name":"Pine"} at /a/name', "Fir"),
        ('{"a":[true,false,null]} at /a/1', "false"),
        ('{"tags":["dev","qa","prod"]} at /tags/2', "prod"),
        ('{"a/b":{"~x":13}} at /a~1b/~0x', "13"),
        ('{"items":[{"k":"p"},{"k":"q"}]} at /items/1/k', "q"),
        ('{"":{"a":7}} at //a', "7"),
        ('{"x":null,"X":true} at /x', "null"),
        ('[["abc","def"],["uvw","xyz"]] at /1/0', "uvw"),
        ('{"0":"zero","1":"one"} at /0', "zero"),
        ('{"u":{"v":{"w":"end"}}} at /u/v/w', "end"),
    ], "Resolve the JSON Pointer. Return the scalar value without quotes.")

    group("text", [
        ("Convert parseHTTPResponse to lowercase snake_case.", "parse_http_response"),
        ("Convert user_profile_name to lower camelCase.", "userProfileName"),
        ("Convert device-status-code to PascalCase.", "DeviceStatusCode"),
        ("Reverse the characters in 'airflow'.", "wolfria"),
        ("Sort these ASCII names ascending and join with commas: zeta,alpha,beta.", "alpha,beta,zeta"),
        ("Remove consecutive duplicates from aaabbbcccaa, preserving order.", "abca"),
        ("Give the initials of 'North Atlantic Ridge' in uppercase.", "NAR"),
        ("Convert '  Batch Report  ' to a lowercase slug with one hyphen between words.", "batch-report"),
        ("Replace just the first 'cat' in 'cat-cat-cat' with 'dog'.", "dog-cat-cat"),
        ("Return the part after the last dot in archive.tar.gz.", "gz"),
    ])

    group("shell", [
        ("printf '%s' one two", "onetwo"),
        ("printf '%s\\n' a b c | tail -n 1", "c"),
        ("name=planet; echo ${#name}", "6"),
        ("false || echo fallback", "fallback"),
        ("printf 'banana' | tr a o", "bonono"),
        ("echo red:green:blue | cut -d: -f2", "green"),
        ("echo $(( 19 % 5 ))", "4"),
        ("printf 'a\\nb\\na\\n' | sort | uniq | wc -l", "2"),
        ("x='abc.txt'; echo ${x%.txt}", "abc"),
        ("echo 'one two three' | awk '{print $2}'", "two"),
    ], "Reason about this POSIX shell example without executing anything. What output remains after trimming?")

    group("git", [
        ("Show the current working tree and staging area status.", "status"),
        ("Show the history of commits.", "log"),
        ("Compare two revisions as a patch.", "diff"),
        ("List local branches by default.", "branch"),
        ("Who last modified each line of a source file?", "blame"),
        ("Make a new local repository in an empty directory.", "init"),
        ("Download refs and objects without merging them.", "fetch"),
        ("Copy an existing repository into a new local directory.", "clone"),
        ("Apply the changes of an existing commit onto the current branch.", "cherry-pick"),
        ("Record staged contents as a new commit.", "commit"),
    ], "Name the standard Git subcommand that matches this description. Omit git and all arguments.")

    group("algorithm", [
        ("Shortest path in an unweighted graph. A DFS B BFS C heap sort", "B"),
        ("First in, first out. A stack B tree C queue", "C"),
        ("Most recent unmatched opening parenthesis. A stack B queue C set", "A"),
        ("Find the largest k elements in a stream with bounded memory. A quicksort B min-heap C linked list of all elements", "B"),
        ("Prefix lookup in a dictionary. A trie B stack C queue", "A"),
        ("Merge overlapping intervals after sorting by start. A backtracking B scan C recursion only", "B"),
        ("Order dependent build tasks in a directed acyclic graph. A radix sort B bisection C topological sort", "C"),
        ("Cache repeated calls to a pure expensive function. A memoization B parsing C sorting", "A"),
        ("Detect cycles in a singly linked list with O(1) additional memory. A hash all nodes B two pointers C binary search", "B"),
        ("Process the item with the highest priority next. A FIFO B unordered set C priority queue", "C"),
    ], "Choose the best data structure or algorithm. Return only the letter A, B or C.")

    group("units", [
        ("Convert 3 MiB to bytes.", "3145728"),
        ("A batch processes 75 rows every 0.5 seconds. Rows per second?", "150"),
        ("How many milliseconds are in 2 minutes?", "120000"),
        ("A 10 percent reduction in 450 ms leaves how many milliseconds?", "405"),
        ("Number of complete 8-byte records in a 99-byte buffer?", "12"),
        ("One worker takes 4 seconds per task. How many seconds do 5 parallel workers need for 25 tasks, assuming perfect balance?", "20"),
        ("Minimum pages for 101 records, each page holds 10.", "11"),
        ("A 1280 by 720 image contains how many pixels?", "921600"),
        ("Convert 2000 microseconds to milliseconds.", "2"),
        ("Nine failures among 300 requests. Error rate as a percentage?", "3"),
    ], "Calculate the value. Return only a decimal integer without commas, units or percent signs.")

    group("tests", [
        ("Which value is the first invalid index of an array of length 7?", "7"),
        ("Integers accepted iff 3 <= x < 10. Largest accepted input?", "9"),
        ("A string may contain at most 80 characters. First rejected length?", "81"),
        ("Capacity 32, currently 29 items. Number of additional items that fit?", "3"),
        ("Minimum number of base-10 digits to express nonnegative 1000?", "4"),
        ("Valid range is [0,255]. Nearest invalid negative integer?", "-1"),
        ("One initial attempt and at most 4 retries. Maximum attempts?", "5"),
        ("An inclusive date interval runs from Monday to Friday of one week. How many dates?", "5"),
        ("A list has indices from 0 through 22 inclusive. Length?", "23"),
        ("A 12-hour clock wraps to 1 after 12. Display 6 hours after 10?", "4"),
    ], "For this boundary test return only the expected integer.")

    group("config", [
        ("Cron minute field for exactly the first minute of each hour (HH:00).", "0"),
        ("Typical file extension of a TypeScript file without JSX, including the dot.", ".ts"),
        ("Standard Rust Cargo package manifest filename.", "Cargo.toml"),
        ("Node.js package manifest filename.", "package.json"),
        ("Name of the YAML boolean false in lowercase.", "false"),
        ("TCP port in http://localhost:8123/v1.", "8123"),
        ("Path component of https://example.org/v2/items?limit=10#top.", "/v2/items"),
        ("Separator between a key and value in a standard JSON object.", ":"),
        ("Base ten representation of hexadecimal 0x2A.", "42"),
        ("The environment variable HOME is /tmp/user. Expand $HOME/config.json.", "/tmp/user/config.json"),
    ])

    group("chinese", [
        ("将字符串‘星河代码’按字符逆序。", "码代河星"),
        ("字符串‘中文abc’按 Unicode 码点计算长度是多少？只输出数字。", "5"),
        ("将中文数字‘一千零二十’转为阿拉伯数字。", "1020"),
        ("一周内星期三之后第两天是星期几？以‘星期’开头。", "星期五"),
        ("‘今天写代码，明天写测试’中‘写’出现几次？只输出数字。", "2"),
        ("文件路径 /项目/资料/说明.md 的文件名是什么？", "说明.md"),
        ("将 2026年3月7日 写成 YYYY-MM-DD。", "2026-03-07"),
        ("把‘开发|测试|发布’中的分隔符改成中文顿号。", "开发、测试、发布"),
        ("从‘状态=完成；耗时=3秒’提取状态值。", "完成"),
        ("用英文半角逗号拼接‘猫’和‘狗’。", "猫,狗"),
    ], zh=True)

    group("code_zh", [
        ("Python 代码 print(2**5) 输出什么？", "32"),
        ("Python 空字典调用 len 得到什么整数？", "0"),
        ("Python 中表示逻辑真的布尔字面量是什么？", "True"),
        ("SQL 查询去除重复行使用哪个大写关键字？", "DISTINCT"),
        ("CSS 中设置文字颜色的属性名是什么？", "color"),
        ("在 HTML 中无序列表的标签名是什么？不带尖括号。", "ul"),
        ("JavaScript 中声明常量使用哪个小写关键字？", "const"),
        ("Python 表示空值的内置常量名是什么？", "None"),
        ("正则表达式中，表示前一项出现零次或多次的单个符号是什么？", "*"),
        ("在 Git 提交对象中，通常用哪个大写符号名称指向当前检出的提交？", "HEAD"),
    ], zh=True)

    group("formats", [
        ("Represent the integer 13 in binary without a prefix.", "1101"),
        ("Convert binary 10110 to decimal.", "22"),
        ("Write decimal 255 as a two-digit uppercase hexadecimal number.", "FF"),
        ("Represent a literal ampersand with a named HTML entity.", "&amp;"),
        ("Encode a single space with URL percent encoding.", "%20"),
        ("Convert 09:45 plus 90 minutes to HH:MM.", "11:15"),
        ("Rewrite the date 31/12/2025 from DD/MM/YYYY to YYYY-MM-DD.", "2025-12-31"),
        ("Format 7 as a four digit zero-padded decimal number.", "0007"),
        ("Give the CSV column count of this one row: a,\"b,c\",d", "3"),
        ("What is the MIME type for a JSON document?", "application/json"),
    ])

    group("logic", [
        ("If x=7 and y=4, is x>y and x-y==3? Return yes or no.", "yes"),
        ("Topologically sort A,B,C if A needs C and C needs B. Join with commas.", "B,C,A"),
        ("Given [7,3,8,4,2], return the median.", "4"),
        ("What element occurs most often in [a,b,c,b,c,b]?", "b"),
        ("First value strictly larger than 9 in [2,5,9,9,12,20].", "12"),
        ("A queue receives K, M, R then removes one. Which element is next to leave?", "M"),
        ("Stack initially empty. Push A, push B, pop, push C. What is on top?", "C"),
        ("The only moves are A to B and B to C. How many moves from A to C?", "2"),
        ("Start with 1. Repeat 'multiply by 2, then add 1' three times. Result?", "15"),
        ("How many distinct strings of length 3 can be formed with alphabet {x,y} if repetition is allowed?", "8"),
    ])

    group("read_file", [
        ("In project.ini what is the release value?", "amber-14", {"project.ini": "[app]\nrelease=amber-14\n"}),
        ("Read settings.json and return the integer under retries.", "17", {"settings.json": '{"retries":17,"delay":5}\n'}),
        ("Return just the first line of NOTES.txt.", "island-hawk", {"NOTES.txt": "island-hawk\nsecond\n"}),
        ("Which color is listed on line 3 of colors.txt?", "teal", {"colors.txt": "blue\nsilver\nteal\n"}),
        ("Return the value of the Python constant REGION in cfg.py, omitting quotes.", "west-violet", {"cfg.py": 'REGION = "west-violet"\n'}),
        ("What exact version string is stored in VERSION?", "7.2.9-beta.3", {"VERSION": "7.2.9-beta.3\n"}),
        ("Read src/version.ts and report the integer REV.", "472", {"src/version.ts": "export const REV = 472;\n"}),
        ("Return the name following Owner in TEAM.md.", "Mara", {"TEAM.md": "# Team\nOwner: Mara\n"}),
        ("Read flags.toml. What is the boolean literal for dark_mode?", "true", {"flags.toml": "dark_mode = true\nlight = false\n"}),
        ("What identifier follows 'ticket=' in build.txt?", "XY-7081", {"build.txt": "branch=trunk\nticket=XY-7081\n"}),
    ])

    group("read_reason", [
        ("Return the sum of the numbers in data.csv.", "39", {"data.csv": "7,19,13\n"}),
        ("Which key in metrics.json has the highest numerical value?", "violet", {"metrics.json": '{"silver":5,"violet":26,"sky":18}\n'}),
        ("Return the number of unique names in names.txt.", "3", {"names.txt": "Zed\nKai\nZed\nLou\n"}),
        ("Without executing compute.py, predict the printed decimal number.", "49", {"compute.py": "def f(x):\n    return x*x\nprint(f(7))\n"}),
        ("Which function in lib.js returns a boolean?", "visible", {"lib.js": "function size(){return 8}\nfunction visible(){return true}\n"}),
        ("Read README.md and return its first heading in uppercase without the #.", "RIVER MAP", {"README.md": "# River Map\nGraph coordinates\n"}),
        ("From report.tsv, give the name of the item with the lowest price.", "spoon", {"report.tsv":"item\tprice\nfork\t7\nspoon\t3\nknife\t9\n"}),
        ("Read app.yaml and return the difference between max and min.", "58", {"app.yaml": "max: 70\nmin: 12\n"}),
        ("Read sample.txt and return the longest word.", "telescope", {"sample.txt": "moon rain telescope sun\n"}),
        ("Which date is latest in days.txt? Keep YYYY-MM-DD.", "2027-04-18", {"days.txt": "2027-04-18\n2027-01-13\n2026-12-30\n"}),
    ])
    assert len(suite) == len({t["id"] for t in suite}) == len({t["prompt"] for t in suite}) == 200
    return suite


def fingerprint():
    return hashlib.sha256(json.dumps(tasks(), sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def grade(task, answer, read_ok):
    """No arm, latency, model identity or repeat index reaches this function."""
    expected = task["acceptable"]
    text = unicodedata.normalize("NFC", answer.strip())
    exact = text in expected
    normalized = text
    if task["category"] == "complexity":
        normalized = re.sub(r"\s+", "", normalized)
        expected = [re.sub(r"\s+", "", s) for s in expected]
    passed = normalized in expected and (not task["files"] or read_ok)
    return dict(exact=exact, correct=passed, requires_read=bool(task["files"]))
