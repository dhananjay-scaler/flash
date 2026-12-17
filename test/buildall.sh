#!/bin/bash
# Box-side: build every frontend entry, one app at a time, through the live builder; per-app time, RSS and own errors.
# Run on the box: copy to /opt/flash/run/buildall.sh, start with nohup; results in /opt/flash/run/buildall.{txt,errors}.
ask_once() { python3 -c 'import socket,sys;s=socket.socket(socket.AF_UNIX);s.settimeout(900);s.connect("/opt/flash/run/builder.sock");s.sendall((sys.argv[1]+"\n").encode());print(s.makefile().readline().strip())' "$1"; }
ask() { for _ in $(seq 1 90); do ask_once "$1" 2>/dev/null && return 0; sleep 2; done; echo "builder unreachable"; }
R=/opt/flash/run/buildall.txt; : > $R; : > /opt/flash/run/buildall.errors
for i in $(seq 1 60); do e=$(ask entries 2>/dev/null) && [ -n "$e" ] && break; sleep 2; done
echo "entries: $(wc -w <<<"$e")" >> $R
apps=$(tr ' ' '\n' <<<"$e" | grep -v '^frontend/\(base\|styles\)$' | awk -F/ '{print $1"/"$2}' | sort -u)
echo "apps: $(wc -l <<<"$apps")" >> $R
for a in $apps; do
  names=$(tr ' ' '\n' <<<"$e" | awk -F/ -v a="$a" '($1"/"$2)==a' | tr '\n' ' ')
  t=$(date +%s.%N); r=$(ask "ensure $names" 2>&1); dt=$(echo "$(date +%s.%N) - $t" | bc)
  st=$(ask status 2>/dev/null); rss=$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("rssMB"))' "$st" 2>/dev/null)
  err=$(python3 - "$st" "$a" "$names" <<'PY' 2>/dev/null
import json, sys
last = json.loads(sys.argv[1])["last"]; names = sys.argv[3].split()
errs, owners = last["errors"], last.get("owners") or [None] * len(last["errors"])
mine = [e for e, o in zip(errs, owners) if o is None or set(o) & set(names)]
open("/opt/flash/run/buildall.errors", "a").write("".join("### %s\n%s\n" % (sys.argv[2], e) for e in mine))
print(len(mine), "|", " / ".join(e.split("\n")[0][:80] + " :: " + next((l for l in e.split("\n") if "rror" in l), "")[:160] for e in mine[:2]))
PY
)
  printf '%s entries=%s time=%.1fs reply=[%s] rss=%sMB errors=%s\n' "$a" "$(wc -w <<<"$names")" "$dt" "$r" "$rss" "$err" >> $R
done
echo DONE >> $R
