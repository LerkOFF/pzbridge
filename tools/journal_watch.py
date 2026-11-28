#!/usr/bin/env python3
"""Следить за журналом игрока PZBridge: компактные строки, пачками.

Читает новые записи ~/Zomboid/Lua/pzbridge_journal.txt (как tail -F),
пропускает служебные (tick, swing) и печатает действия, убийства и урон
одной строкой; строки собираются в пачку и выводятся раз в --every секунд.

    python3 tools/journal_watch.py --every 120
"""
import argparse
import json
import os
import time


def fmt(r):
    k = r.get("kind")
    t = r.get("t", "")
    if k in ("tick", "swing"):
        return None
    if k == "action":
        a = r.get("action", "").replace("IS", "").replace("Action", "")
        s = f"{t} {a} {(r.get('item') or {}).get('name', '')}".rstrip()
        fr = (r.get("from") or {}).get("type", "")
        to = (r.get("to") or {}).get("type", "")
        if fr or to:
            s += f" [{fr}->{to}]"
        if r.get("object"):
            s += f" obj={r['object']}"
        if r.get("body_part"):
            s += f" part={r['body_part']}"
        if r.get("room"):
            s += f" @{r['room']}"
        return s
    if k == "kill":
        return f"{t} KILL weapon={r.get('weapon')} floor={r.get('on_floor')} hp={r.get('hp')}"
    if k == "damage":
        return f"{t} DAMAGE {r.get('type')} {r.get('amount')} hp={r.get('hp')}"
    return f"{t} {k} {r.get('note', '')}".rstrip()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", default=os.path.expanduser(os.environ.get("PZBRIDGE_DIR", "~/Zomboid/Lua")) + "/pzbridge_journal.txt")
    ap.add_argument("--every", type=float, default=120, help="seconds between batches (0 = every line)")
    args = ap.parse_args()
    while not os.path.exists(args.file):
        time.sleep(2)
    f = open(args.file, encoding="utf-8")
    f.seek(0, os.SEEK_END)
    buf, last = [], time.time()
    while True:
        line = f.readline()
        if line:
            try:
                s = fmt(json.loads(line))
            except ValueError:
                s = None
            if s:
                if args.every <= 0:
                    print(s, flush=True)
                else:
                    buf.append(s)
            continue
        # файл могли пересоздать
        try:
            if os.stat(args.file).st_size < f.tell():
                f.close()
                f = open(args.file, encoding="utf-8")
        except OSError:
            pass
        if buf and time.time() - last >= args.every:
            print(" || ".join(buf), flush=True)
            buf, last = [], time.time()
        elif not buf:
            last = time.time()
        time.sleep(1)


if __name__ == "__main__":
    main()
