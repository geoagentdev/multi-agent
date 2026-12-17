"""将只读判读与验证单上的每条编号标准逐行核对。仅使用标准库。"""
import json
from pathlib import Path
import re
import sys


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("重复 JSON 字段")
    return result


def check(task, verdict):
    expected = [line.strip() for line in task.splitlines()
                if re.match(r"^\s*[0-9]+[.、)]", line)]
    if not expected or any(not re.match(rf"^{i}\. \S", line)
                           for i, line in enumerate(expected, 1)):
        raise ValueError("验证标准须从 1. 开始逐行连续编号")
    data = json.loads(verdict, object_pairs_hook=unique_keys)
    if not isinstance(data, dict) or set(data) != {"status", "criteria", "notes", "human_action"}:
        raise ValueError("判读字段不符")
    if not all(isinstance(data[k], str) for k in ("status", "notes", "human_action")):
        raise ValueError("判读字段类型不符")
    rows = data["criteria"]
    if not isinstance(rows, list) or len(rows) != len(expected):
        raise ValueError("返回的标准条数不符")
    blocked = data["status"] != "ready" or bool(data["human_action"].strip())
    failed = data["status"] == "failed"
    for line, row in zip(expected, rows):
        if (not isinstance(row, dict) or set(row) != {"criterion", "result", "evidence"}
                or not all(isinstance(v, str) for v in row.values())
                or row["criterion"].strip() != line):
            raise ValueError("标准内容、顺序或字段不符")
        failed |= row["result"] == "fail"
        blocked |= row["result"] != "pass" or not row["evidence"].strip()
    if failed:
        return 21, "有标准未满足"
    if blocked:
        return 20, "证据不全、需要人工处理或判读未通过"
    return 0, f"{len(rows)} 条标准均通过"


if __name__ == "__main__":
    try:
        code, message = check(*(Path(p).read_text(encoding="utf-8-sig") for p in sys.argv[1:]))
    except (OSError, ValueError) as error:
        code, message = 20, f"无法确认判读结果，{error}"
    print(message)
    sys.exit(code)
