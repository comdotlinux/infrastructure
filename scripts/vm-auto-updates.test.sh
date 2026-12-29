#!/usr/bin/env bash
# Offline test for vm-auto-updates.sh: ssh runs the remote script locally; sudo and the
# VM's commands are stubs.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
mkdir "$tmp/bin" "$tmp/conf"
cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
while [[ $1 == -o ]]; do shift 2; done
echo "$1" >>"$LOG.host"
shift
exec bash -c "$*"
EOF
cat >"$tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG.sudo"
[[ $1 != tee ]] || cat >"$LOG.settings"
EOF
cat >"$tmp/bin/timedatectl" <<'EOF'
#!/usr/bin/env bash
echo "$FAKE_TZ"
EOF
cat >"$tmp/bin/apt-config" <<'EOF'
#!/usr/bin/env bash
[[ -n $FAKE_IGNORED ]] || cat "$LOG.settings"
EOF
printf '#!/usr/bin/env bash\n' >"$tmp/bin/unattended-upgrade"
chmod +x "$tmp/bin/"*
echo 'export ARM1_SSH=user@arm.example.org' >"$tmp/conf/arm-1.vars"
echo 'export MICRO1_SSH=user@micro.example.org' >"$tmp/conf/micro-1.vars"
export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" FAKE_TZ=Etc/UTC FAKE_IGNORED=''

failures=0
run() { # expected-exit name args...
  local want=$1 name=$2 got=0
  shift 2
  export LOG="$tmp/$name"
  "$here/vm-auto-updates.sh" "$@" >"$LOG.out" 2>&1 || got=$?
  if [[ $got == "$want" ]]; then echo "ok   $name: $(tail -n 1 "$LOG.out")"
  else echo "FAIL $name (exit $got): $(<"$LOG.out")"; failures=$((failures + 1)); fi
}
has() { grep -qF -- "$2" "$tmp/$1" || { echo "FAIL $1 lacks: $2"; failures=$((failures + 1)); }; }

run 0 arm arm-1
run 0 micro micro-1
has arm.host user@arm.example.org
has micro.host user@micro.example.org
has arm.settings 'Automatic-Reboot-Time "04:30";'
has micro.settings 'Automatic-Reboot-Time "04:00";'
for l in 'Automatic-Reboot "true";' 'Origins-Pattern { "origin=*"; };' 'APT::Periodic::Unattended-Upgrade "1";' '"--force-confold"'; do
  has arm.settings "$l"
done
has arm.sudo 'tee /etc/apt/apt.conf.d/52infrastructure-auto-updates'
has arm.sudo 'systemctl enable --now apt-daily.timer apt-daily-upgrade.timer'
has arm.sudo 'systemd-run --quiet --no-block --unit=auto-updates-first-run-'
has arm.sudo 'sh -c apt-get update && unattended-upgrade'

FAKE_TZ=Europe/Berlin run 1 timezone arm-1
[[ ! -e $tmp/timezone.sudo ]] || { echo "FAIL changed a VM that is not on UTC"; failures=$((failures + 1)); }
FAKE_IGNORED=1 run 1 ignored arm-1
grep -q systemd-run "$tmp/ignored.sudo" && { echo "FAIL started a run without the settings"; failures=$((failures + 1)); }
run 1 usage other
exit "$failures"
