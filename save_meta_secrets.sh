#!/usr/bin/env bash
# save_meta_secrets.sh: asks for the two Meta secrets and writes them straight into
# /opt/setter/.env on the server. Nothing is shown on screen, nothing is saved on the Mac.
# Run on the Mac:  bash ~/Downloads/save_meta_secrets.sh
set -euo pipefail
SSH_TARGET="${SETTER_SSH:-setter}"
# The two app ids are not secret. Set them before running, for example:
#   META_APP_ID=123 INSTAGRAM_APP_ID=456 bash save_meta_secrets.sh
: "${META_APP_ID:?Set META_APP_ID first (Meta App Dashboard, not secret)}"
: "${INSTAGRAM_APP_ID:?Set INSTAGRAM_APP_ID first (Meta App Dashboard, not secret)}"

echo "Paste each secret when asked. Nothing appears while you paste. That is normal."
echo
read -r -s -p "1/2  Paste the App secret, then press Enter: " A; echo
read -r -s -p "2/2  Paste the Instagram app secret, then press Enter: " B; echo
echo

IFS= read -r -d '' REMOTE <<'EOF' || true
set -euo pipefail
umask 077
cd "${SETTER_DIR:-/opt/setter}"
IFS= read -r A || true
IFS= read -r B || true
IFS= read -r APP_ID || true
IFS= read -r IG_APP_ID || true
A=$(printf '%s' "$A" | tr -d '[:space:]')
B=$(printf '%s' "$B" | tr -d '[:space:]')
bad() { echo "NOT SAVED: $1"; echo "(lengths received: ${#A} and ${#B}; a Meta secret is 32 characters, only 0-9 and a-f)"; exit 1; }
[ -n "$A" ] && [ -n "$B" ] || bad "one of the two was empty."
if printf '%s' "$A$B" | grep -q '[^0-9a-f]'; then bad "a secret contains other characters. Copy only the secret itself, not the label in front of it."; fi
[ "${#A}" -eq 32 ] && [ "${#B}" -eq 32 ] || bad "a secret does not have 32 characters."
[ "$A" != "$B" ] || bad "both secrets are identical. They must be two different values."
[ -f .env ] || bad ".env not found on the server."
OLD_TOKEN=$(grep '^META_VERIFY_TOKEN=' .env | head -1 | cut -d= -f2- || true)
[ -n "$OLD_TOKEN" ] || OLD_TOKEN="vt_$(openssl rand -hex 24)"
cp .env .env.bak
grep -v -E '^(META_APP_ID|META_APP_SECRET|INSTAGRAM_APP_ID|INSTAGRAM_APP_SECRET|META_VERIFY_TOKEN)=' .env.bak > .env.new || true
{
  echo "META_APP_ID=$APP_ID"
  echo "META_APP_SECRET=$A"
  echo "INSTAGRAM_APP_ID=$IG_APP_ID"
  echo "INSTAGRAM_APP_SECRET=$B"
  echo "META_VERIFY_TOKEN=$OLD_TOKEN"
} >> .env.new
mv .env.new .env
chmod 600 .env .env.bak
echo "SAVED on the server in /opt/setter/.env (file is readable by root only):"
grep -E '^(META_APP_ID|INSTAGRAM_APP_ID)=' .env | sed 's/^/  /'
for k in META_APP_SECRET INSTAGRAM_APP_SECRET META_VERIFY_TOKEN; do
  v=$(grep "^$k=" .env | cut -d= -f2-); echo "  $k=(hidden, ${#v} characters)"
done
echo "  other lines kept: $(grep -c -v -E '^(META_|INSTAGRAM_)' .env)"
EOF

printf '%s\n%s\n%s\n%s\n' "$A" "$B" "$META_APP_ID" "$INSTAGRAM_APP_ID" | ssh "$SSH_TARGET" "$REMOTE"
unset A B
