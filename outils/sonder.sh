#!/bin/sh
# Appelle l'API 10 fois par seconde pendant N secondes, et affiche une ligne
# par seconde : le nombre de réponses réussies (sur 10) et les pods qui ont répondu.
# Usage : outils/sonder.sh 30
N=${1:-30}
URL=${URL:-http://127.0.0.1:8080/api/v1/sysinfo}
ok=0; ko=0
for s in $(seq 1 "$N"); do
	r=""; n=0
	for i in 1 2 3 4 5 6 7 8 9 10; do
		h=$(curl -s -m 0.5 "$URL" | jq -r '.os.hostname' 2>/dev/null)
		if [ -n "$h" ]; then n=$((n+1)); r="$r ${h##*-}"; fi
		sleep 0.05
	done
	ok=$((ok+n)); ko=$((ko+10-n))
	printf '%3ds %2d/10 %s\n' "$s" "$n" "$(echo $r | tr ' ' '\n' | sort | uniq -c | awk '{printf "%s×%s ", $2, $1}')"
done
echo "total : $ok réussies, $ko échouées"
