#!/bin/bash
# WordPress Toolkit Pro - management actions, runs as root (started by the panel).
# Usage: wptool.sh ACTION DOMAIN|- EXTRA|- NONCE
#   ACTION: list | login | update | backup | backups | delbackup | restore | ssl | language | uninstall | errlog | debug | getsched | setsched | cron | plugins | pluginop | maint | verify | admins | resetpw | tidy | migrate | speed | speedinfo | serverop | autocache | selfupdate | updates
set -uo pipefail
PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTION="${1:-}"; DOMAIN="${2:--}"; EXTRA="${3:--}"; NONCE="${4:-}"
[ "$DOMAIN" = "-" ] && DOMAIN=""
[ "$EXTRA" = "-" ] && EXTRA=""
LOGDIR=/var/log/wptoolkit; BACKUPROOT=/home/wptoolkit-backups
umask 077
mkdir -p "$LOGDIR"; chmod 700 "$LOGDIR"
[[ "$ACTION" =~ ^(list|login|update|backup|backups|delbackup|restore|ssl|language|uninstall|errlog|debug|getsched|setsched|cron|plugins|pluginop|maint|verify|admins|resetpw|tidy|migrate|speed|speedinfo|serverop|autocache|selfupdate|updates)$ ]] || exit 1
[[ "$NONCE" =~ ^[0-9a-f]{12}$ ]] || exit 1

# one job of the same kind at a time (a duplicate start simply exits)
ID="$ACTION-${DOMAIN:-all}"
exec 9>"/var/run/wptoolkit-job-$ID.lock"
flock -n 9 || exit 0
exec >"$LOGDIR/job-$ID.log" 2>&1
echo "__START__ $NONCE"

fail(){ echo "ERROR: $*"; echo "__DONE__ FAIL"; exit 1; }
ok(){ echo "__DONE__ OK"; exit 0; }

PHPBIN=""
for v in lsphp83 lsphp84 lsphp82 lsphp81 lsphp85 lsphp80; do
  [ -x "/usr/local/lsws/$v/bin/php" ] && { PHPBIN="/usr/local/lsws/$v/bin/php"; break; }
done
[ -n "$PHPBIN" ] || fail "no lsphp binary found"
[ -x /usr/local/bin/wp ] || fail "WP-CLI not found (/usr/local/bin/wp)"
wpd(){ local d="$1"; shift; "$PHPBIN" -d memory_limit=512M /usr/local/bin/wp --allow-root --path="$d" "$@"; }

DBROOT="$(cat /etc/cyberpanel/mysqlPassword 2>/dev/null)"
MYSQLBIN="$(command -v mariadb || command -v mysql)"
DUMPBIN="$(command -v mariadb-dump || command -v mysqldump)"
export MYSQL_PWD="$DBROOT"

need_dir(){
  [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || fail "invalid domain"
  HOMEDIR="/home/$DOMAIN"; DIR="$HOMEDIR/public_html"
  [ -d "$DIR" ] || fail "$DIR does not exist - create the website in CyberPanel first"
  SITEUSER="$(stat -c %U "$HOMEDIR")"
  [ -n "$SITEUSER" ] && [ "$SITEUSER" != "root" ] || fail "cannot determine site owner"
  exec 8>"/var/run/wptoolkit-$DOMAIN.lock"
  flock -n 8 || fail "another operation is already running for $DOMAIN"
}
need_site(){
  need_dir
  [ -f "$DIR/wp-config.php" ] || fail "no WordPress found in $DIR"
}
fix_perms(){
  chown -R "$SITEUSER:$SITEUSER" "$DIR"
  chown "$SITEUSER:nogroup" "$DIR"
  chmod 750 "$DIR"
}
UPDCACHE=/var/lib/wptoolkit/updates
purge_cache(){ rm -f "$UPDCACHE/${DOMAIN:-none}"; wpd "$DIR" litespeed-purge all --skip-themes >/dev/null 2>&1 || true; }

# ---------- speed helpers (Redis object cache, PHP version, LiteSpeed optimization) ----------
DBMAP=/etc/wptoolkit/redis-db.conf
redis_up(){ command -v redis-cli >/dev/null 2>&1 && [ "$(redis-cli ping 2>/dev/null)" = "PONG" ]; }
site_lsphp(){ grep -ho 'lsphp[0-9][0-9]*' "/usr/local/lsws/conf/vhosts/$1/vhost.conf" 2>/dev/null | head -1; }
phpredis_ok(){ [ -x "/usr/local/lsws/$1/bin/php" ] && "/usr/local/lsws/$1/bin/php" -m 2>/dev/null | grep -qix redis; }
dotted(){ local v="${1#lsphp}"; echo "${v:0:1}.${v:1}"; }   # lsphp82 -> 8.2
restart_ls(){ systemctl restart lsws >/dev/null 2>&1 || /usr/local/lsws/bin/lswsctrl restart >/dev/null 2>&1; pkill -f lsphp >/dev/null 2>&1; sleep 3; }
lso_get(){ wpd "$DIR" litespeed-option get "$1" --skip-themes 2>/dev/null | tail -1; }
lso_set(){ wpd "$DIR" litespeed-option set "$1" "$2" --skip-themes >/dev/null 2>&1; }
is_on(){ case "$1" in 1|true|on|yes) return 0;; *) return 1;; esac; }
redis_db_for(){   # stable Redis database number (1-63) per domain
  mkdir -p /etc/wptoolkit; chmod 700 /etc/wptoolkit; touch "$DBMAP"; chmod 600 "$DBMAP"
  (
    flock 6
    id="$(awk -F'|' -v d="$1" '$1==d{print $2}' "$DBMAP" | head -1)"
    if ! [[ "$id" =~ ^[0-9]+$ ]]; then
      id=""
      for i in $(seq 1 63); do
        awk -F'|' -v i="$i" '$2==i{f=1} END{exit !f}' "$DBMAP" || { id="$i"; break; }
      done
      [ -n "$id" ] || exit 1
      echo "$1|$id" >> "$DBMAP"
    fi
    echo "$id"
  ) 6>/var/run/wptoolkit-redisdb.lock
}
http_code(){ curl -s -o /dev/null -w '%{http_code}' --max-time 30 -A 'Mozilla/5.0 (WPToolkit health check)' "$1" 2>/dev/null; }
ocache_enable(){   # needs DIR DOMAIN; prints a reason and returns 1 when it cannot be done
  redis_up || { echo "Redis is not running on this server - install it in \"Server & speed\" first."; return 1; }
  local v; v="$(site_lsphp "$DOMAIN")"
  if [ -n "$v" ] && ! phpredis_ok "$v"; then echo "PHP $(dotted "$v") of this site has no redis extension - install it in \"Server & speed\" first."; return 1; fi
  if ! wpd "$DIR" plugin is-active litespeed-cache --skip-themes >/dev/null 2>&1; then
    echo "Installing LiteSpeed Cache..."
    wpd "$DIR" plugin install litespeed-cache --activate --skip-themes 2>&1 | tail -1
    fix_perms
    wpd "$DIR" plugin is-active litespeed-cache --skip-themes >/dev/null 2>&1 || { echo "LiteSpeed Cache could not be activated."; return 1; }
  fi
  local id; id="$(redis_db_for "$DOMAIN")" || { echo "No free Redis database left (1-63)."; return 1; }
  lso_set object-kind 1 && lso_set object-host localhost && lso_set object-port 6379 && lso_set object-db_id "$id" \
    && lso_set object-persistent true && lso_set object true || { echo "Could not change LiteSpeed Cache settings."; return 1; }
  purge_cache
  # health check: if the site breaks with the object cache, switch it off again at once
  local url code
  url="$(wpd "$DIR" option get home --skip-plugins --skip-themes 2>/dev/null | head -1)"
  sleep 2
  code="$(http_code "$url/?wpt_check=$(openssl rand -hex 4)")"
  echo "Health check: HTTP ${code:-000}"
  if ! [[ "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
    rm -f "$DIR/wp-content/object-cache.php"
    lso_set object false
    purge_cache
    echo "The site did not answer correctly with the Redis object cache - it was switched OFF again and the site is restored (HTTP $(http_code "$url/?wpt_check=$(openssl rand -hex 4)"))."
    echo "Last errors:"
    tail -n 6 "$DIR/wp-content/debug.log" 2>/dev/null | cut -c1-300
    tail -n 6 "$HOMEDIR/logs/$DOMAIN.error_log" 2>/dev/null | cut -c1-300
    return 1
  fi
  echo "Redis object cache is ON (Redis database $id)."
}
speed_status(){
  local v ver oc db js css
  v="$(site_lsphp "$DOMAIN")"; ver="${v:+$(dotted "$v")}"
  if [ -n "$v" ] && phpredis_ok "$v"; then echo "SPEED|php|${ver:-?}|yes"; else echo "SPEED|php|${ver:-?}|no"; fi
  if redis_up; then echo "SPEED|redis|running"; else echo "SPEED|redis|off"; fi
  if wpd "$DIR" plugin is-active litespeed-cache --skip-themes >/dev/null 2>&1; then
    echo "SPEED|lscache|active"
    oc="$(lso_get object)"; db="$(lso_get object-db_id)"
    if is_on "$oc"; then echo "SPEED|ocache|on|${db:-0}"; else echo "SPEED|ocache|off|-"; fi
    js="$(lso_get optm-js_defer)"; css="$(lso_get optm-css_min)"
    if [ "${js:-0}" != "0" ] && is_on "${js:-0}"; then echo "SPEED|opt|full"; elif is_on "${css:-0}"; then echo "SPEED|opt|safe"; else echo "SPEED|opt|off"; fi
  else
    echo "SPEED|lscache|missing"; echo "SPEED|ocache|off|-"; echo "SPEED|opt|off"
  fi
}

do_backup(){   # prints path of the new archive in BACKUP_FILE
  [ -n "$DBROOT" ] && [ -n "$DUMPBIN" ] || fail "database tools or root password not available"
  mkdir -p "$BACKUPROOT/$DOMAIN"; chmod 700 "$BACKUPROOT" "$BACKUPROOT/$DOMAIN"
  local ts dbname tmp
  ts="$(date +%Y%m%d-%H%M%S)"
  dbname="$(wpd "$DIR" config get DB_NAME --skip-plugins --skip-themes 2>/dev/null | tail -1)"
  [ -n "$dbname" ] || fail "cannot read DB_NAME from wp-config.php"
  tmp="$(mktemp -d "$BACKUPROOT/.tmp.XXXXXX")"
  # low CPU and disk priority, so the panel and the websites stay responsive while a backup runs
  nice -n 10 ionice -c3 "$DUMPBIN" -uroot --single-transaction --default-character-set=utf8mb4 "$dbname" > "$tmp/db.sql" \
    || { rm -rf "$tmp"; fail "database dump failed"; }
  BACKUP_FILE="$BACKUPROOT/$DOMAIN/$DOMAIN-$ts.tar.gz"
  # A live site writes files all the time (cache, logs, sessions). GNU tar then exits with 1 ("file changed
  # as we read it") but the archive is complete - only 2 or more is a real failure. Cache and temporary
  # folders are left out: they are rebuilt by WordPress and only make the copy bigger.
  local rc=0
  nice -n 10 ionice -c3 tar -czf "$BACKUP_FILE" --warning=no-file-changed --warning=no-file-removed \
    --exclude='public_html/wp-content/cache' --exclude='public_html/wp-content/litespeed' \
    --exclude='public_html/wp-content/upgrade' --exclude='public_html/wp-content/upgrade-temp-backup' \
    --exclude='public_html/wp-content/debug.log' --exclude='public_html/wp-content/et-cache' \
    -C "$tmp" db.sql -C "$HOMEDIR" public_html || rc=$?
  if [ "$rc" -ge 2 ] || [ ! -s "$BACKUP_FILE" ]; then
    rm -rf "$tmp" "$BACKUP_FILE"; fail "archive failed (tar exit $rc)"
  fi
  [ "$rc" -eq 1 ] && echo "Note: some files changed while they were copied (normal on a live site); the backup is complete."
  rm -rf "$tmp"
  tar -tzf "$BACKUP_FILE" >/dev/null 2>&1 || fail "archive verification failed"
  echo "Backup saved: $BACKUP_FILE ($(du -h "$BACKUP_FILE" | cut -f1))"
  local keep
  keep="$(awk -F'|' -v d="$DOMAIN" '$1==d{print $3}' /etc/wptoolkit/schedule.conf 2>/dev/null | head -1)"
  [[ "$keep" =~ ^[0-9]+$ ]] && [ "$keep" -ge 2 ] || keep=7
  ls -1t "$BACKUPROOT/$DOMAIN"/*.tar.gz 2>/dev/null | tail -n +$((keep+1)) | xargs -r rm -f   # keep the newest N (default 7)
}

case "$ACTION" in

list)
  # fast: WordPress version from version.php, address and language in one WP-CLI call without plugins,
  # all sites in parallel. Update counts come from the separate "updates" action.
  TMPL="$(mktemp -d)"
  for cfg in /home/*/public_html/wp-config.php; do
    [ -e "$cfg" ] || continue
    dir="$(dirname "$cfg")"; dom="$(basename "$(dirname "$dir")")"
    [[ "$dom" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || continue
    (
      ver="$(sed -n "s/.*\$wp_version *= *'\([^']*\)'.*/\1/p" "$dir/wp-includes/version.php" 2>/dev/null | head -1)"
      info="$(timeout 40 "$PHPBIN" -d memory_limit=256M /usr/local/bin/wp --allow-root --path="$dir" --skip-plugins --skip-themes \
        eval 'echo get_option("siteurl"), "|", get_option("WPLANG");' 2>/dev/null | tail -1)"
      url="${info%%|*}"; lang="${info#*|}"
      [[ "$url" =~ ^https?:// ]] || url=""
      [[ "$lang" =~ ^[a-z]{2,3}(_[A-Z]{2})?$ ]] || lang="en_US"
      sv="$(site_lsphp "$dom")"
      c="$(cat "$UPDCACHE/$dom" 2>/dev/null)"; [[ "$c" =~ ^[0-9?]+\|[0-9?]+\|[0-9?]+$ ]] || c="-|-|-"
      echo "SITE|$dom|${ver:-?}|$c|${url//|/}|$lang|${sv:+$(dotted "$sv")}" > "$TMPL/$dom"
    ) &
  done
  wait
  cat "$TMPL"/* 2>/dev/null | sort -t'|' -k2,2
  rm -rf "$TMPL"
  ok ;;

updates)
  # update counts per site (core / plugins / themes), in parallel, cached for 6 hours.
  # EXTRA "cached" = reuse fresh cache entries, "fresh" = check everything again.
  mode="${EXTRA:-cached}"; [[ "$mode" =~ ^(cached|fresh)$ ]] || fail "invalid option"
  mkdir -p "$UPDCACHE"; chmod 700 "$UPDCACHE"
  for cfg in /home/*/public_html/wp-config.php; do
    [ -e "$cfg" ] || continue
    dir="$(dirname "$cfg")"; dom="$(basename "$(dirname "$dir")")"
    [[ "$dom" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || continue
    f="$UPDCACHE/$dom"
    if [ "$mode" = cached ] && [ -f "$f" ] && [ -z "$(find "$f" -mmin +360 2>/dev/null)" ]; then continue; fi
    (
      T(){ timeout 120 "$PHPBIN" -d memory_limit=512M /usr/local/bin/wp --allow-root --path="$dir" "$@" 2>/dev/null | tail -1; }
      core="$(T core check-update --format=count --skip-plugins --skip-themes)"
      plug="$(T plugin list --update=available --format=count --skip-plugins --skip-themes)"
      thm="$(T theme list --update=available --format=count --skip-plugins --skip-themes)"
      [[ "$core" =~ ^[0-9]+$ ]] || core="?"; [[ "$plug" =~ ^[0-9]+$ ]] || plug="?"; [[ "$thm" =~ ^[0-9]+$ ]] || thm="?"
      echo "$core|$plug|$thm" > "$f.tmp" && mv "$f.tmp" "$f"
    ) &
  done
  wait
  for f in "$UPDCACHE"/*; do
    [ -f "$f" ] || continue
    dom="$(basename "$f")"; [ -f "/home/$dom/public_html/wp-config.php" ] || { rm -f "$f"; continue; }
    echo "UPDS|$dom|$(cat "$f")"
  done
  ok ;;

login)
  need_site
  MU="$DIR/wp-content/mu-plugins"; mkdir -p "$MU"
  cat > "$MU/wpt-login.php" <<'PHP'
<?php
// WordPress Toolkit Pro: one-time admin login link (valid for 2 minutes, single use).
add_action('init', function () {
  if (empty($_GET['wpt_login']) || !is_string($_GET['wpt_login'])) { return; }
  $d = get_option('wpt_login_token');
  if (!$d) { return; }
  $p = explode('|', $d);
  if (count($p) !== 3) { return; }
  if (time() > (int)$p[1] || !hash_equals($p[0], hash('sha256', $_GET['wpt_login']))) {
    wp_die('Login link expired or invalid.');
  }
  delete_option('wpt_login_token');
  wp_set_current_user((int)$p[2]);
  wp_set_auth_cookie((int)$p[2], false);
  wp_safe_redirect(admin_url());
  exit;
});
PHP
  chmod 755 "$MU"; chmod 644 "$MU/wpt-login.php"
  chown -R "$SITEUSER:$SITEUSER" "$MU"
  uid="$(wpd "$DIR" user list --role=administrator --field=ID --number=1 --skip-plugins --skip-themes 2>/dev/null | head -1)"
  [[ "$uid" =~ ^[0-9]+$ ]] || fail "no administrator account found"
  tok="$(openssl rand -hex 24)"
  hash="$(printf '%s' "$tok" | sha256sum | cut -d' ' -f1)"
  exp=$(( $(date +%s) + 120 ))
  wpd "$DIR" option update wpt_login_token "$hash|$exp|$uid" --skip-plugins --skip-themes >/dev/null 2>&1 || fail "cannot store login token"
  url="$(wpd "$DIR" option get siteurl --skip-plugins --skip-themes 2>/dev/null | head -1)"
  [ -n "$url" ] || fail "cannot read site URL"
  echo "LOGINURL|$url/wp-login.php?wpt_login=$tok"
  echo "Link is valid for 2 minutes and works once."
  ok ;;

backup)
  need_site
  do_backup
  ok ;;

backups)
  [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || fail "invalid domain"
  for f in $(ls -1t "$BACKUPROOT/$DOMAIN"/*.tar.gz 2>/dev/null); do
    echo "BACKUP|$(basename "$f")|$(stat -c %s "$f")|$(stat -c %y "$f" | cut -c1-16)"
  done
  ok ;;

delbackup)
  [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || fail "invalid domain"
  [ -n "$EXTRA" ] || fail "no backup selected"
  n=0
  IFS=',' read -ra NAMES <<< "$EXTRA"
  for f in "${NAMES[@]}"; do
    [[ "$f" =~ ^[a-z0-9.-]+-[0-9]{8}-[0-9]{6}\.tar\.gz$ ]] || fail "invalid backup name: $f"
    case "$f" in "$DOMAIN"-*) ;; *) fail "backup $f belongs to another site";; esac
    t="$BACKUPROOT/$DOMAIN/$f"
    if [ -f "$t" ] && [ ! -L "$t" ]; then rm -f -- "$t" && { n=$((n+1)); echo "Deleted $f"; }; else echo "Not found: $f"; fi
  done
  echo "Deleted $n backup(s)."
  ok ;;

errlog)
  [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || fail "invalid domain"
  [[ "$EXTRA" =~ ^(vhost|wp|php):(50|200|500)$ ]] || fail "invalid log request"
  HOMEDIR="/home/$DOMAIN"; [ -d "$HOMEDIR" ] || fail "$HOMEDIR does not exist"
  SRC="${EXTRA%%:*}"; NL="${EXTRA##*:}"
  case "$SRC" in
    vhost) LF="$HOMEDIR/logs/$DOMAIN.error_log"; LABEL="Web server error log (OpenLiteSpeed)";;
    wp)    LF="$HOMEDIR/public_html/wp-content/debug.log"; LABEL="WordPress debug.log";;
    php)   LF="$HOMEDIR/public_html/error_log"; LABEL="PHP error_log";;
  esac
  echo "== $LABEL =="
  if [ ! -e "$LF" ]; then
    echo "File not found: $LF"
    case "$SRC" in
      wp) echo "WordPress debug logging is off or nothing has been logged yet. Use \"Enable debug\" and reload the page that fails.";;
      php) echo "No PHP error_log in the site root - no PHP errors were written there.";;
      vhost) echo "Files in $HOMEDIR/logs:"; ls -1 "$HOMEDIR/logs" 2>/dev/null | head -20;;
    esac
    ok
  fi
  REAL="$(realpath "$LF" 2>/dev/null)"
  case "$REAL" in "$HOMEDIR"/*) ;; *) fail "log path leaves the site directory - refusing to read it";; esac
  [ -f "$REAL" ] || fail "not a regular file"
  echo "File: $LF   size: $(du -h "$REAL" | cut -f1)   modified: $(stat -c %y "$REAL" | cut -c1-16)"
  echo "--- last $NL lines ---"
  tail -n "$NL" "$REAL" | cut -c1-1500
  ok ;;

debug)
  need_site
  case "$EXTRA" in
    on)
      wpd "$DIR" config set WP_DEBUG true --raw --skip-plugins --skip-themes >/dev/null 2>&1 || fail "cannot edit wp-config.php"
      wpd "$DIR" config set WP_DEBUG_LOG true --raw --skip-plugins --skip-themes >/dev/null 2>&1
      wpd "$DIR" config set WP_DEBUG_DISPLAY false --raw --skip-plugins --skip-themes >/dev/null 2>&1
      WC="$DIR/wp-content"; HT="$WC/.htaccess"; touch "$HT"
      if ! grep -q "BEGIN WPT-DEBUGLOG" "$HT"; then
        printf '\n# BEGIN WPT-DEBUGLOG\n<Files "debug.log">\nOrder allow,deny\nDeny from all\n</Files>\n# END WPT-DEBUGLOG\n' >> "$HT"
      fi
      chown "$SITEUSER:$SITEUSER" "$DIR/wp-config.php" "$HT"; chmod 644 "$HT"
      purge_cache
      echo "Debug logging is ON (errors go to wp-content/debug.log, not shown on the page; the file is blocked from the web)."
      echo "Reload the failing page, then open \"WordPress debug.log\". Turn debug OFF when finished - it slows the site and the log grows."
      ;;
    off)
      wpd "$DIR" config set WP_DEBUG false --raw --skip-plugins --skip-themes >/dev/null 2>&1 || fail "cannot edit wp-config.php"
      wpd "$DIR" config set WP_DEBUG_LOG false --raw --skip-plugins --skip-themes >/dev/null 2>&1
      chown "$SITEUSER:$SITEUSER" "$DIR/wp-config.php"
      purge_cache
      echo "Debug logging is OFF."
      ;;
    clear)
      L="$DIR/wp-content/debug.log"
      if [ -f "$L" ] && [ ! -L "$L" ]; then : > "$L"; echo "debug.log cleared."; else echo "No debug.log to clear."; fi
      ;;
    *) fail "unknown debug option";;
  esac
  ok ;;

getsched)
  CONF=/etc/wptoolkit/schedule.conf
  for cfg in /home/*/public_html/wp-config.php; do
    [ -e "$cfg" ] || continue
    dom="$(basename "$(dirname "$(dirname "$cfg")")")"
    [[ "$dom" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || continue
    line="$(awk -F'|' -v d="$dom" '$1==d{print $2"|"$3}' "$CONF" 2>/dev/null | head -1)"
    freq="${line%%|*}"; keep="${line##*|}"
    [[ "$freq" =~ ^(off|daily|weekly)$ ]] || freq=off
    [[ "$keep" =~ ^[0-9]+$ ]] || keep=7
    last="$(ls -1t "$BACKUPROOT/$dom"/*.tar.gz 2>/dev/null | head -1)"; lastd=""
    [ -n "$last" ] && lastd="$(stat -c %y "$last" | cut -c1-16)"
    echo "SCHED|$dom|$freq|$keep|$lastd"
  done
  ok ;;

setsched)
  [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || fail "invalid domain"
  [[ "$EXTRA" =~ ^(off|daily|weekly):([2-9]|[1-5][0-9]|60)$ ]] || fail "invalid schedule"
  freq="${EXTRA%%:*}"; keep="${EXTRA##*:}"
  CONF=/etc/wptoolkit/schedule.conf
  mkdir -p /etc/wptoolkit; chmod 700 /etc/wptoolkit; touch "$CONF"; chmod 600 "$CONF"
  exec 7>/var/run/wptoolkit-sched.lock; flock 7
  awk -F'|' -v d="$DOMAIN" '$1!=d' "$CONF" > "$CONF.new"
  echo "$DOMAIN|$freq|$keep" >> "$CONF.new"; mv "$CONF.new" "$CONF"; chmod 600 "$CONF"
  SELF="$(readlink -f "$0")"
  if awk -F'|' '$2!="off"{f=1} END{exit !f}' "$CONF"; then
    printf '# WordPress Toolkit Pro scheduled backups\nSHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n15 3 * * * root /bin/bash %s cron - - 000000000000 >/dev/null 2>&1\n' "$SELF" > /etc/cron.d/wptoolkit
    chmod 644 /etc/cron.d/wptoolkit
    echo "Scheduled: $DOMAIN $freq, keeping the newest $keep backups. Backups run at 03:15 server time (weekly: Sunday)."
  else
    rm -f /etc/cron.d/wptoolkit
    echo "Scheduled backups are off for all sites. Keeping the newest $keep backups of $DOMAIN."
  fi
  ok ;;

cron)
  CONF=/etc/wptoolkit/schedule.conf
  SELF="$(readlink -f "$0")"
  dow="$(date +%u)"
  [ -f "$CONF" ] || { echo "No schedule configured."; ok; }
  while IFS='|' read -r dom freq keep; do
    [[ "$dom" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || continue
    case "$freq" in daily) ;; weekly) [ "$dow" = 7 ] || continue ;; *) continue ;; esac
    echo "== $dom ($freq) =="
    bash "$SELF" backup "$dom" - "$(openssl rand -hex 6)"
    tail -n 2 "$LOGDIR/job-backup-$dom.log" 2>/dev/null
  done < "$CONF"
  ok ;;

plugins)
  need_site
  wpd "$DIR" plugin list --fields=name,status,update,version --format=csv --skip-plugins --skip-themes 2>/dev/null | tail -n +2 | while IFS=',' read -r n st up ver; do
    [[ "$n" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]] && echo "PLUGIN|$n|$st|$up|$ver"
  done
  wpd "$DIR" theme list --fields=name,status,update,version --format=csv --skip-plugins --skip-themes 2>/dev/null | tail -n +2 | while IFS=',' read -r n st up ver; do
    [[ "$n" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]] && echo "THEME|$n|$st|$up|$ver"
  done
  ok ;;

pluginop)
  need_site
  [[ "$EXTRA" =~ ^(plugin-activate|plugin-deactivate|plugin-update|theme-activate|theme-update|plugins-deactivate-all|plugins-restore):([A-Za-z0-9][A-Za-z0-9._-]{0,99}|-)$ ]] || fail "invalid request"
  OP="${EXTRA%%:*}"; SLUG="${EXTRA#*:}"
  PREV="$BACKUPROOT/$DOMAIN/.prev-active"
  case "$OP" in
    plugin-activate)   wpd "$DIR" plugin activate "$SLUG" 2>&1 || fail "activation failed" ;;
    plugin-deactivate) wpd "$DIR" plugin deactivate "$SLUG" --skip-plugins --skip-themes 2>&1 || fail "deactivation failed" ;;
    plugin-update)     echo "== Safety backup =="; do_backup; wpd "$DIR" plugin update "$SLUG" 2>&1 || fail "update failed"; fix_perms; purge_cache ;;
    theme-activate)    wpd "$DIR" theme activate "$SLUG" 2>&1 || fail "activation failed" ;;
    theme-update)      echo "== Safety backup =="; do_backup; wpd "$DIR" theme update "$SLUG" 2>&1 || fail "update failed"; fix_perms; purge_cache ;;
    plugins-deactivate-all)
      mkdir -p "$BACKUPROOT/$DOMAIN"; chmod 700 "$BACKUPROOT" "$BACKUPROOT/$DOMAIN"
      wpd "$DIR" plugin list --status=active --field=name --skip-plugins --skip-themes 2>/dev/null > "$PREV"
      echo "Active plugins before: $(wc -l < "$PREV")"
      wpd "$DIR" plugin deactivate --all --skip-plugins --skip-themes 2>&1 || fail "deactivation failed"
      purge_cache
      echo "All plugins are off. Reload the site to see whether the problem is gone, then use \"Restore plugins\"." ;;
    plugins-restore)
      [ -s "$PREV" ] || fail "no saved plugin list for this site (nothing to restore)"
      while read -r pl; do
        [[ "$pl" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]] && wpd "$DIR" plugin activate "$pl" 2>&1 | tail -1
      done < "$PREV"
      purge_cache; echo "Plugins restored." ;;
  esac
  ok ;;

maint)
  need_site
  [[ "$EXTRA" =~ ^(on|off|status)$ ]] || fail "invalid option"
  case "$EXTRA" in
    on)  wpd "$DIR" maintenance-mode activate --skip-plugins --skip-themes 2>&1 || fail "cannot activate maintenance mode"
         chown "$SITEUSER:$SITEUSER" "$DIR/.maintenance" 2>/dev/null; chmod 644 "$DIR/.maintenance" 2>/dev/null
         purge_cache
         echo "RESULT|ON"; echo "Maintenance mode is ON: visitors see a \"briefly unavailable\" page (HTTP 503, search engines treat it as temporary). Admins stay logged in." ;;
    off) wpd "$DIR" maintenance-mode deactivate --skip-plugins --skip-themes 2>&1 || true
         rm -f "$DIR/.maintenance"; purge_cache
         echo "RESULT|OFF"; echo "Maintenance mode is OFF." ;;
    status) if [ -f "$DIR/.maintenance" ]; then echo "RESULT|ON"; echo "Maintenance mode is ON."; else echo "RESULT|OFF"; echo "Maintenance mode is OFF."; fi ;;
  esac
  ok ;;

verify)
  need_site
  echo "== WordPress core files =="
  core_out="$(wpd "$DIR" core verify-checksums 2>&1)"; echo "$core_out" | head -60
  echo "== Plugins from wordpress.org =="
  plug_out="$(wpd "$DIR" plugin verify-checksums --all 2>&1)"; echo "$plug_out" | head -80
  bad="$(printf '%s\n%s\n' "$core_out" "$plug_out" | grep -v '^Error:' | grep -ciE "doesn't verify|should not exist|file was added|doesn't exist|is missing")"
  if [ "$bad" -gt 0 ]; then echo "RESULT|ISSUES|$bad"; echo "Found $bad file(s) that differ from the official release. Modified or unknown files can mean an infection or a manual edit - review them."
  else echo "RESULT|CLEAN"; echo "All checked files match the official releases (premium and custom plugins/themes cannot be checked this way)."; fi
  ok ;;

admins)
  need_site
  wpd "$DIR" user list --role=administrator --fields=ID,user_login,user_email --format=csv --skip-plugins --skip-themes 2>/dev/null | tail -n +2 | while IFS=',' read -r id lg em; do
    [[ "$id" =~ ^[0-9]+$ ]] && echo "ADMIN|$id|$lg|$em"
  done
  ok ;;

resetpw)
  need_site
  [[ "$EXTRA" =~ ^[0-9]{1,9}$ ]] || fail "invalid user id"
  wpd "$DIR" user list --role=administrator --field=ID --skip-plugins --skip-themes 2>/dev/null | grep -qx "$EXTRA" || fail "user $EXTRA is not an administrator of this site"
  pw="$(openssl rand -base64 36 | tr -dc 'A-Za-z0-9' | head -c 20)"
  [ "${#pw}" -ge 16 ] || fail "could not generate a password"
  wpd "$DIR" user update "$EXTRA" --user_pass="$pw" --skip-plugins --skip-themes >/dev/null 2>&1 || fail "password change failed"
  wpd "$DIR" user session destroy "$EXTRA" --all --skip-plugins --skip-themes >/dev/null 2>&1 || true
  echo "NEWPASS|$pw"
  echo "Password changed and the user was logged out everywhere."
  ok ;;

migrate)
  [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || fail "invalid destination domain"
  UPLOADROOT=/home/wptoolkit-migrations; INCOMING="$UPLOADROOT/incoming"
  KEEP_ARCHIVE=0
  if [[ "$EXTRA" =~ ^[0-9a-f]{32}$ ]]; then          # uploaded through the browser
    MID="$EXTRA"
    ARCHIVE="$(find "$UPLOADROOT" -maxdepth 1 -type f \( -name "$MID.zip" -o -name "$MID.tar.gz" \) -print -quit 2>/dev/null)"
  elif [[ "$EXTRA" =~ ^local:[A-Za-z0-9._-]{1,120}$ ]]; then   # file copied to the server folder (scp/SFTP)
    MID="$(openssl rand -hex 16)"; KEEP_ARCHIVE=1
    ARCHIVE="$INCOMING/${EXTRA#local:}"
  else fail "invalid migration source"; fi
  [ -n "${ARCHIVE:-}" ] && [ -f "$ARCHIVE" ] && [ ! -L "$ARCHIVE" ] || fail "archive not found"
  [ -n "$DBROOT" ] && [ -n "$MYSQLBIN" ] || fail "database tools or root password not available"
  need_dir
  STG="$(mktemp -d "$UPLOADROOT/.stage.XXXXXX")" || fail "cannot create staging directory"
  CANDIDATE="$HOMEDIR/.wpt-migrate-$MID"; PREVIOUS="$HOMEDIR/.wpt-previous-$MID"; DESTDIR="$DIR"
  DBN=""; DBU=""; DB_CREATED=0; OLD_MOVED=0; NEW_INSTALLED=0; MIGRATION_OK=0
  migration_cleanup(){
    local rc=$?
    if [ "$MIGRATION_OK" != 1 ]; then
      if [ "$OLD_MOVED" = 1 ]; then
        if [ "$NEW_INSTALLED" = 1 ] && [ -d "$DESTDIR" ]; then rm -rf -- "$DESTDIR"; fi
        if [ -d "$PREVIOUS" ] && [ ! -e "$DESTDIR" ]; then mv -- "$PREVIOUS" "$DESTDIR" || echo "WARNING: automatic rollback failed; previous site remains at $PREVIOUS"; fi
      fi
      [ -d "$CANDIDATE" ] && rm -rf -- "$CANDIDATE"
      if [ "$DB_CREATED" = 1 ]; then
        printf '%s\n' "DROP DATABASE IF EXISTS \`$DBN\`; DROP USER IF EXISTS '$DBU'@'localhost'; FLUSH PRIVILEGES;" | "$MYSQLBIN" -uroot >/dev/null 2>&1 || echo "WARNING: failed to remove temporary database $DBN"
      fi
    fi
    [ -d "$STG" ] && rm -rf -- "$STG"
    if [ "$KEEP_ARCHIVE" = 0 ] && [ -f "$ARCHIVE" ]; then rm -f -- "$ARCHIVE"; fi
    return "$rc"
  }
  trap migration_cleanup EXIT
  echo "== 1/7 Unpacking and validating the archive =="
  FOUND_OUTPUT="$(python3 -I "$PLUGIN_DIR/migrate_extract.py" "$ARCHIVE" "$STG/extracted" 2>&1)" || fail "archive validation failed: $FOUND_OUTPUT"
  mapfile -t FOUND <<< "$FOUND_OUTPUT"
  [ "${#FOUND[@]}" -ge 2 ] || fail "could not identify WordPress files and the SQL dump"
  SRCWP="${FOUND[$((${#FOUND[@]}-2))]}"; SQLFILE="${FOUND[$((${#FOUND[@]}-1))]}"
  [ -f "$SRCWP/wp-config.php" ] && [ -f "$SQLFILE" ] || fail "backup is incomplete"
  [ ! -e "$CANDIDATE" ] && [ ! -e "$PREVIOUS" ] || fail "staging path already exists"
  echo "WordPress files: $SRCWP"; echo "Database dump:   $SQLFILE ($(du -h "$SQLFILE" | cut -f1))"
  if [ -f "$DIR/wp-config.php" ]; then echo "== Safety backup of the current destination site =="; do_backup; fi
  DBTAG="${MID:0:16}"; DBN="wpt_${DBTAG}"; DBU="wpt_${DBTAG}"; DBPW="$(openssl rand -hex 24)"
  echo "== 2/7 Creating a dedicated database =="
  DB_CREATED=1
  printf '%s\n' "CREATE DATABASE \`$DBN\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci; CREATE USER '$DBU'@'localhost' IDENTIFIED BY '$DBPW'; GRANT ALL ON \`$DBN\`.* TO '$DBU'@'localhost'; FLUSH PRIVILEGES;" | "$MYSQLBIN" -uroot || fail "could not create the database"
  echo "== 3/7 Importing the database =="
  # drop CREATE DATABASE/USE lines and DEFINER clauses; map MySQL 8 collations that MariaDB does not know
  sed -E -e '/^(CREATE DATABASE|USE) /d' -e 's/DEFINER=`[^`]*`@`[^`]*`//g' \
         -e 's/utf8mb4_0900_ai_ci/utf8mb4_unicode_520_ci/g' -e 's/utf8mb4_0900_as_cs/utf8mb4_unicode_520_ci/g' "$SQLFILE" \
    | MYSQL_PWD="$DBPW" "$MYSQLBIN" --default-character-set=utf8mb4 -u"$DBU" "$DBN" || fail "database import failed"
  echo "== 4/7 Preparing the files (the live site is not touched yet) =="
  mv -- "$SRCWP" "$CANDIDATE" || fail "could not stage the WordPress files"
  find "$CANDIDATE" -maxdepth 1 -type f \( -name '*.sql' -o -name '*.sql.gz' \) -delete     # never leave a DB dump in the web root
  DIR="$CANDIDATE"
  for kv in "DB_NAME=$DBN" "DB_USER=$DBU" "DB_PASSWORD=$DBPW" "DB_HOST=localhost"; do
    "$PHPBIN" -d memory_limit=512M /usr/local/bin/wp --allow-root --path="$DIR" config set "${kv%%=*}" "${kv#*=}" --type=constant --skip-plugins --skip-themes >/dev/null 2>&1 || fail "could not update ${kv%%=*} in wp-config.php"
  done
  [ -f "$DIR/wp-content/object-cache.php" ] && mv -- "$DIR/wp-content/object-cache.php" "$DIR/wp-content/object-cache.php.source-server" && echo "Disabled the object-cache drop-in from the old server."
  [ -f "$DIR/.htaccess" ] && mv -- "$DIR/.htaccess" "$DIR/.htaccess.source-server"
  printf '%s\n' '# BEGIN WordPress' 'RewriteEngine On' 'RewriteRule .* - [E=HTTP_AUTHORIZATION:%{HTTP:Authorization}]' 'RewriteBase /' 'RewriteRule ^index\.php$ - [L]' 'RewriteCond %{REQUEST_FILENAME} !-f' 'RewriteCond %{REQUEST_FILENAME} !-d' 'RewriteRule . /index.php [L]' '# END WordPress' > "$DIR/.htaccess"
  fix_perms
  echo "== 5/7 Updating site addresses =="
  OLDURL="$(wpd "$DIR" option get siteurl --skip-plugins --skip-themes 2>/dev/null | head -1)"
  OLDHOME="$(wpd "$DIR" option get home --skip-plugins --skip-themes 2>/dev/null | head -1)"
  [[ "$OLDURL" =~ ^https?:// ]] || fail "cannot read the site address from the imported database (check the SQL dump)"
  SCHEME=http; CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  if [ -s "$CERT" ] && openssl x509 -in "$CERT" -noout >/dev/null 2>&1; then SCHEME=https; fi
  NEWURL="$SCHEME://$DOMAIN"
  for old in "$OLDURL" "$OLDHOME"; do
    [[ "$old" =~ ^https?:// ]] || continue
    [ "$old" = "$NEWURL" ] && continue
    wpd "$DIR" search-replace "$old" "$NEWURL" --all-tables --skip-columns=guid --skip-plugins --skip-themes 2>&1 | tail -2 || fail "search-replace failed"
  done
  wpd "$DIR" option update home "$NEWURL" --skip-plugins --skip-themes >/dev/null 2>&1 || fail "could not update the home address"
  wpd "$DIR" option update siteurl "$NEWURL" --skip-plugins --skip-themes >/dev/null 2>&1 || fail "could not update the site address"
  wpd "$DIR" db query "SELECT 1" --skip-plugins --skip-themes >/dev/null 2>&1 || fail "WordPress cannot reach the new database"
  wpd "$DIR" rewrite flush --skip-plugins --skip-themes >/dev/null 2>&1 || true
  fix_perms
  echo "== 6/7 Switching the prepared site into place =="
  mv -- "$DESTDIR" "$PREVIOUS" || fail "could not preserve the existing document root"
  OLD_MOVED=1
  mv -- "$CANDIDATE" "$DESTDIR" || fail "could not activate the migrated site; the previous site will be restored"
  NEW_INSTALLED=1; DIR="$DESTDIR"
  fix_perms; purge_cache
  MIGRATION_OK=1
  echo "== 7/7 Done =="
  echo "Migrated to $NEWURL. The previous document root is kept at $PREVIOUS."
  echo "Check the site before DNS: add '<this-server-ip> $DOMAIN' to your computer's hosts file."
  echo "After DNS points here, issue SSL in CyberPanel and use 'Switch to https'."
  ok ;;

tidy)
  need_site
  [[ "$EXTRA" =~ ^(cache|db)$ ]] || fail "invalid option"
  if [ "$EXTRA" = cache ]; then
    wpd "$DIR" cache flush 2>&1 | tail -1
    purge_cache
    echo "Caches cleared (WordPress object cache and LiteSpeed Cache if installed)."
  else
    echo "== Safety backup =="; do_backup
    size_before="$(wpd "$DIR" db size --size_format=mb --skip-plugins --skip-themes 2>/dev/null | tail -1)"
    rev="$(wpd "$DIR" post list --post_type=revision --format=ids --skip-plugins --skip-themes 2>/dev/null)"
    echo "Revisions found: $(wc -w <<< "$rev")"
    [ -n "$rev" ] && printf '%s\n' $rev | xargs -r -n 100 "$PHPBIN" -d memory_limit=512M /usr/local/bin/wp --allow-root --path="$DIR" post delete --force --skip-plugins --skip-themes 2>&1 | tail -1
    for st in spam trash; do
      ids="$(wpd "$DIR" comment list --status=$st --format=ids --skip-plugins --skip-themes 2>/dev/null)"
      echo "Comments ($st): $(wc -w <<< "$ids")"
      [ -n "$ids" ] && printf '%s\n' $ids | xargs -r -n 100 "$PHPBIN" -d memory_limit=512M /usr/local/bin/wp --allow-root --path="$DIR" comment delete --force --skip-plugins --skip-themes 2>&1 | tail -1
    done
    echo "== Expired transients =="
    wpd "$DIR" transient delete --expired --skip-plugins --skip-themes 2>&1 | tail -1
    echo "== Optimizing tables =="
    wpd "$DIR" db optimize --skip-plugins --skip-themes 2>&1 | tail -1
    purge_cache
    echo "Database size: ${size_before:-?} MB -> $(wpd "$DIR" db size --size_format=mb --skip-plugins --skip-themes 2>/dev/null | tail -1) MB"
  fi
  ok ;;

update)
  need_site
  echo "== Safety backup =="
  do_backup
  echo "== Core =="
  wpd "$DIR" core update 2>&1
  wpd "$DIR" core update-db 2>&1 | tail -2
  echo "== Plugins =="
  wpd "$DIR" plugin update --all 2>&1
  echo "== Themes =="
  wpd "$DIR" theme update --all 2>&1
  wpd "$DIR" language core update >/dev/null 2>&1
  fix_perms; purge_cache
  echo "WordPress now: $(wpd "$DIR" core version --skip-plugins --skip-themes 2>/dev/null)"
  ok ;;

ssl)
  need_site
  CRT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  [ -f "$CRT" ] || fail "no certificate - issue SSL in CyberPanel first (Websites > List Websites > Manage > Issue SSL)"
  ISS="$(openssl x509 -in "$CRT" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
  SUB="$(openssl x509 -in "$CRT" -noout -subject 2>/dev/null | sed 's/^subject=//')"
  [ -n "$ISS" ] && [ "$ISS" != "$SUB" ] || fail "the certificate is self-signed - issue a real SSL in CyberPanel first"
  cur="$(wpd "$DIR" option get siteurl --skip-plugins --skip-themes 2>/dev/null | head -1)"
  echo "Current site URL: $cur"
  echo "== Safety backup =="
  do_backup
  echo "== Switching addresses to https =="
  wpd "$DIR" search-replace "http://$DOMAIN" "https://$DOMAIN" --all-tables --skip-columns=guid 2>&1 | tail -3
  wpd "$DIR" search-replace "http://www.$DOMAIN" "https://www.$DOMAIN" --all-tables --skip-columns=guid 2>&1 | tail -3
  HT="$DIR/.htaccess"; touch "$HT"
  if ! grep -q "BEGIN WPT-HTTPS" "$HT"; then
    { printf '# BEGIN WPT-HTTPS\nRewriteEngine On\nRewriteCond %%{HTTPS} !=on\nRewriteRule ^(.*)$ https://%%{HTTP_HOST}/$1 [R=301,L]\n# END WPT-HTTPS\n\n'; cat "$HT"; } > "$HT.new" && mv "$HT.new" "$HT"
    echo "Added http->https redirect to .htaccess"
  fi
  chmod 644 "$HT"
  fix_perms; purge_cache
  echo "Site URL now: $(wpd "$DIR" option get siteurl --skip-plugins --skip-themes 2>/dev/null | head -1)"
  ok ;;

restore)
  need_dir
  [[ "$EXTRA" =~ ^[a-z0-9.-]+-[0-9]{8}-[0-9]{6}\.tar\.gz$ ]] || fail "invalid backup name"
  case "$EXTRA" in "$DOMAIN"-*) ;; *) fail "backup belongs to another site";; esac
  SRC="$BACKUPROOT/$DOMAIN/$EXTRA"
  [ -f "$SRC" ] || fail "backup not found"
  [ -n "$DBROOT" ] && [ -n "$MYSQLBIN" ] || fail "database tools or root password not available"
  STG="$(mktemp -d "$BACKUPROOT/.restore.XXXXXX")"
  trap 'rm -rf "$STG"' EXIT
  echo "== Unpacking $EXTRA =="
  tar -xzf "$SRC" -C "$STG" || fail "cannot unpack backup"
  [ -f "$STG/db.sql" ] && [ -f "$STG/public_html/wp-config.php" ] || fail "backup is incomplete"
  DBN="$(wpd "$STG/public_html" config get DB_NAME --skip-plugins --skip-themes 2>/dev/null | tail -1)"
  [[ "$DBN" =~ ^[A-Za-z0-9_]+$ ]] || fail "cannot read DB_NAME from the backup"
  if [ -f "$DIR/wp-config.php" ]; then
    echo "== Safety backup of the current state =="
    do_backup
  else
    echo "No WordPress currently installed here - skipping the safety backup."
  fi
  DBU="$(wpd "$STG/public_html" config get DB_USER --skip-plugins --skip-themes 2>/dev/null | tail -1)"
  DBPW="$(wpd "$STG/public_html" config get DB_PASSWORD --skip-plugins --skip-themes 2>/dev/null | tail -1)"
  echo "== Restoring database $DBN =="
  printf '%s\n' "DROP DATABASE IF EXISTS \`$DBN\`; CREATE DATABASE \`$DBN\` CHARACTER SET utf8mb4;" | "$MYSQLBIN" -uroot || fail "cannot recreate database"
  if [[ "$DBU" =~ ^[A-Za-z0-9_]{1,32}$ ]] && [[ "$DBPW" =~ ^[A-Za-z0-9_@#%^*+=.:,-]{6,128}$ ]]; then
    # recreate the database user (it is gone after "Remove WP") with the password from the backup's wp-config.php
    printf '%s\n' "CREATE USER IF NOT EXISTS '$DBU'@'localhost' IDENTIFIED BY '$DBPW'; ALTER USER '$DBU'@'localhost' IDENTIFIED BY '$DBPW'; GRANT ALL ON \`$DBN\`.* TO '$DBU'@'localhost'; FLUSH PRIVILEGES;" | "$MYSQLBIN" -uroot \
      || fail "cannot recreate the database user"
  else
    echo "WARNING: database user/password in the backup could not be recreated automatically."
  fi
  "$MYSQLBIN" -uroot "$DBN" < "$STG/db.sql" || fail "database import failed (files untouched; safety backup kept)"
  echo "== Restoring files =="
  find "$DIR" -mindepth 1 -delete
  cp -a "$STG/public_html/." "$DIR/" || fail "copying files failed"
  fix_perms; purge_cache
  echo "Restore finished."
  ok ;;

language)
  need_site
  [[ "$EXTRA" =~ ^[a-z]{2,3}(_[A-Z]{2})?$ ]] || fail "invalid language code"
  if [ "$EXTRA" != "en_US" ]; then
    echo "== Downloading language packs ($EXTRA) =="
    wpd "$DIR" language core install "$EXTRA" 2>&1 || fail "cannot install the core language pack for $EXTRA"
    wpd "$DIR" language plugin install --all "$EXTRA" 2>&1 | tail -3
    wpd "$DIR" language theme install --all "$EXTRA" 2>&1 | tail -3
  fi
  echo "== Switching site language =="
  if ! wpd "$DIR" site switch-language "$EXTRA" 2>&1; then
    if [ "$EXTRA" = "en_US" ]; then wpd "$DIR" option update WPLANG "" 2>&1; else wpd "$DIR" option update WPLANG "$EXTRA" 2>&1; fi
  fi
  echo "== Resetting per-user language to the site default =="
  for uid in $(wpd "$DIR" user list --field=ID --skip-plugins --skip-themes 2>/dev/null); do
    [[ "$uid" =~ ^[0-9]+$ ]] && wpd "$DIR" user meta delete "$uid" locale --skip-plugins --skip-themes >/dev/null 2>&1
  done
  fix_perms; purge_cache
  echo "Site language is now: $EXTRA"
  ok ;;

uninstall)
  need_site
  [ "$EXTRA" = "$DOMAIN" ] || fail "confirmation text does not match the domain"
  [ -n "$DBROOT" ] && [ -n "$MYSQLBIN" ] || fail "database tools or root password not available"
  DBN="$(wpd "$DIR" config get DB_NAME --skip-plugins --skip-themes 2>/dev/null | tail -1)"
  DBU="$(wpd "$DIR" config get DB_USER --skip-plugins --skip-themes 2>/dev/null | tail -1)"
  [[ "$DBN" =~ ^[A-Za-z0-9_]+$ ]] && [[ "$DBU" =~ ^[A-Za-z0-9_]+$ ]] || fail "cannot read database name/user from wp-config.php"
  case "$DBN" in mysql|information_schema|performance_schema|sys|cyberpanel|postfix|roundcube|rainloop|docker) fail "refusing to drop system database $DBN";; esac
  case "$DBU" in root|mysql|cyberpanel|mariadb.sys) fail "refusing to drop system user $DBU";; esac
  echo "== Safety backup (kept after removal) =="
  do_backup
  echo "== Removing database $DBN and user $DBU =="
  printf '%s\n' "DROP DATABASE IF EXISTS \`$DBN\`; DROP USER IF EXISTS '$DBU'@'localhost'; FLUSH PRIVILEGES;" | "$MYSQLBIN" -uroot || fail "cannot drop database"
  echo "== Removing files from $DIR =="
  find "$DIR" -mindepth 1 -maxdepth 1 ! -name '.well-known' ! -name 'cgi-bin' -exec rm -rf {} +
  fix_perms
  echo "WordPress removed from $DOMAIN (the website itself stays in CyberPanel; public_html is empty)."
  echo "The last backup is in $BACKUPROOT/$DOMAIN/ - you can restore it from "Restore from backup"."
  ok ;;
speed)
  need_site
  [[ "$EXTRA" =~ ^(status|test|redis-on|redis-off|opt-safe|opt-full|opt-off|php-(74|80|81|82|83|84|85))$ ]] || fail "invalid option"
  case "$EXTRA" in
    status) speed_status ;;
    test)
      url="$(wpd "$DIR" option get home --skip-plugins --skip-themes 2>/dev/null | head -1)"
      [[ "$url" =~ ^https?:// ]] || fail "cannot read the site address"
      echo "Testing $url (3 requests each)..."
      code="$(http_code "$url/")"; echo "TTFB|code|${code:-000}"
      t(){ curl -s -o /dev/null -w '%{time_starttransfer}' --max-time 60 -A 'Mozilla/5.0 (WPToolkit speed test)' "$1" 2>/dev/null; }
      t "$url/" >/dev/null   # warm the page cache
      sum=0; for i in 1 2 3; do x="$(t "$url/")"; sum="$(awk -v a="$sum" -v b="${x:-0}" 'BEGIN{printf "%.3f", a+b}')"; done
      cached="$(awk -v s="$sum" 'BEGIN{printf "%.2f", s/3}')"
      sum=0; for i in 1 2 3; do x="$(t "$url/?wpt_nocache=$(openssl rand -hex 4)")"; sum="$(awk -v a="$sum" -v b="${x:-0}" 'BEGIN{printf "%.3f", a+b}')"; done
      uncached="$(awk -v s="$sum" 'BEGIN{printf "%.2f", s/3}')"
      echo "TTFB|cached|$cached"; echo "TTFB|uncached|$uncached"
      echo "Server response time - from cache: ${cached}s, without cache (what logged-in users get): ${uncached}s."
      ;;
    redis-on) ocache_enable || fail "Redis object cache was not enabled." ;;
    redis-off)
      wpd "$DIR" plugin is-active litespeed-cache --skip-themes >/dev/null 2>&1 || fail "LiteSpeed Cache is not active"
      lso_set object false || fail "could not change the setting"
      rm -f "$DIR/wp-content/object-cache.php"
      purge_cache; echo "Redis object cache is OFF." ;;
    opt-safe|opt-full|opt-off)
      wpd "$DIR" plugin is-active litespeed-cache --skip-themes >/dev/null 2>&1 || fail "LiteSpeed Cache is not active - turn on Redis cache (it installs it) or install the plugin first"
      on=true; defer=0
      [ "$EXTRA" = opt-off ] && on=false
      [ "$EXTRA" = opt-full ] && defer=1
      lso_set optm-css_min "$on" && lso_set optm-js_min "$on" && lso_set optm-html_min "$on" && lso_set optm-js_defer "$defer" || fail "could not change the settings"
      purge_cache
      case "$EXTRA" in
        opt-safe) echo "Optimization: SAFE (CSS, JS and HTML minified).";;
        opt-full) echo "Optimization: FULL (minified + JavaScript deferred). Check the site - if menus, sliders or forms stop working, switch back to Safe.";;
        opt-off)  echo "Optimization: OFF.";;
      esac ;;
    php-*)
      new="lsphp${EXTRA#php-}"; old="$(site_lsphp "$DOMAIN")"
      [ -x "/usr/local/lsws/$new/bin/php" ] || fail "PHP $(dotted "$new") is not installed on this server (install it in CyberPanel: Server > PHP > Install PHP)"
      [ "$new" != "$old" ] || { echo "The site already uses PHP $(dotted "$new")."; ok; }
      command -v cyberpanel >/dev/null 2>&1 || fail "cyberpanel command not found"
      url="$(wpd "$DIR" option get home --skip-plugins --skip-themes 2>/dev/null | head -1)"
      echo "Switching $DOMAIN from PHP ${old:+$(dotted "$old")} to PHP $(dotted "$new")..."
      cyberpanel changePHP --domainName "$DOMAIN" --php "$(dotted "$new")" 2>&1 | tail -2
      sleep 4
      code="$(http_code "$url/")"
      echo "Health check: HTTP $code"
      if [[ "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
        phpredis_ok "$new" || echo "Note: PHP $(dotted "$new") has no redis extension yet - install it in \"Server & speed\", otherwise the Redis object cache cannot work."
        echo "RESULT|PHP|$(dotted "$new")"
      else
        if [ -n "$old" ]; then
          echo "The site does not answer correctly on PHP $(dotted "$new") - switching back to PHP $(dotted "$old")."
          cyberpanel changePHP --domainName "$DOMAIN" --php "$(dotted "$old")" 2>&1 | tail -1
          sleep 3; echo "Health check after rollback: HTTP $(http_code "$url/")"
        fi
        fail "PHP change rolled back"
      fi ;;
  esac
  ok ;;

speedinfo)
  if command -v redis-server >/dev/null 2>&1 || [ -f /etc/redis/redis.conf ]; then inst=yes; else inst=no; fi
  if redis_up; then
    used="$(redis-cli info memory 2>/dev/null | awk -F: '/^used_memory_human:/{gsub("\r","",$2);print $2}')"
    maxm="$(redis-cli config get maxmemory 2>/dev/null | tail -1)"
    echo "REDIS|$inst|yes|${used:-?}|$(( ${maxm:-0} / 1048576 ))"
  else echo "REDIS|$inst|no|-|0"; fi
  for d in /usr/local/lsws/lsphp[0-9]*; do
    [ -x "$d/bin/php" ] || continue
    v="$(basename "$d")"
    if phpredis_ok "$v"; then echo "PHPV|$(dotted "$v")|${v#lsphp}|yes"; else echo "PHPV|$(dotted "$v")|${v#lsphp}|no"; fi
  done
  mt="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)"; ma="$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)"
  echo "SYS|${mt:-0}|${ma:-0}|$(nproc 2>/dev/null || echo 1)|$(cut -d' ' -f1 /proc/loadavg)"
  if [ -f /etc/cron.d/wptoolkit-autocache ]; then echo "AUTO|on"; else echo "AUTO|off"; fi
  for cfg in /home/*/public_html/wp-config.php; do
    [ -e "$cfg" ] || continue
    dom="$(basename "$(dirname "$(dirname "$cfg")")")"
    [[ "$dom" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || continue
    v="$(site_lsphp "$dom")"; echo "SITEPHP|$dom|${v:+$(dotted "$v")}"
  done
  ok ;;

serverop)
  [[ "$EXTRA" =~ ^(redis-install|autocache-on|autocache-off|phpredis-(74|80|81|82|83|84|85))$ ]] || fail "invalid option"
  case "$EXTRA" in
    redis-install)
      command -v apt-get >/dev/null 2>&1 || fail "only Ubuntu/Debian (apt) is supported"
      echo "== Installing Redis =="
      DEBIAN_FRONTEND=noninteractive apt-get install -y -q redis-server 2>&1 | tail -3
      RC=/etc/redis/redis.conf
      [ -f "$RC" ] || fail "Redis was not installed"
      sed -i 's/^#\? *databases .*/databases 64/' "$RC"
      grep -q '^maxmemory ' "$RC" || printf '\n# WordPress Toolkit Pro\nmaxmemory 256mb\nmaxmemory-policy allkeys-lru\n' >> "$RC"
      systemctl enable redis-server >/dev/null 2>&1; systemctl restart redis-server
      sleep 1; redis_up || fail "Redis does not answer after the installation"
      echo "Redis is running (limit: $(redis-cli config get maxmemory | tail -1 | awk '{print int($1/1048576)}') MB of RAM, 64 databases)." ;;
    phpredis-*)
      v="lsphp${EXTRA#phpredis-}"
      [ -x "/usr/local/lsws/$v/bin/php" ] || fail "PHP $(dotted "$v") is not installed"
      if phpredis_ok "$v"; then echo "PHP $(dotted "$v") already has the redis extension."; ok; fi
      echo "== Installing ${v}-redis =="
      DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${v}-redis" 2>&1 | tail -3
      restart_ls
      phpredis_ok "$v" || fail "the redis extension is still missing for PHP $(dotted "$v")"
      echo "PHP $(dotted "$v") now has the redis extension (web server restarted)." ;;
    autocache-on)
      SELF="$(readlink -f "$0")"
      printf '# WordPress Toolkit Pro - Redis object cache for new sites\nSHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n40 4 * * * root /bin/bash %s autocache - - 000000000000 >/dev/null 2>&1\n' "$SELF" > /etc/cron.d/wptoolkit-autocache
      chmod 644 /etc/cron.d/wptoolkit-autocache
      echo "Automatic cache is ON: every night at 04:40 the toolkit turns on the Redis object cache on sites that have LiteSpeed Cache but not the object cache yet." ;;
    autocache-off)
      rm -f /etc/cron.d/wptoolkit-autocache
      echo "Automatic cache is OFF." ;;
  esac
  ok ;;

autocache)
  redis_up || { echo "Redis is not running - nothing to do."; ok; }
  SELF="$(readlink -f "$0")"
  for cfg in /home/*/public_html/wp-config.php; do
    [ -e "$cfg" ] || continue
    dir="$(dirname "$cfg")"; dom="$(basename "$(dirname "$dir")")"
    [[ "$dom" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])$ ]] || continue
    wpd "$dir" plugin is-active litespeed-cache --skip-themes >/dev/null 2>&1 || { echo "$dom: no LiteSpeed Cache - skipped"; continue; }
    oc="$(wpd "$dir" litespeed-option get object --skip-themes 2>/dev/null | tail -1)"
    if is_on "$oc"; then echo "$dom: already on"; continue; fi
    bash "$SELF" speed "$dom" redis-on "$(openssl rand -hex 6)"
    echo "$dom: $(grep -v -e '^__' -e '^ERROR' "$LOGDIR/job-speed-$dom.log" 2>/dev/null | tail -1)"
  done
  ok ;;

selfupdate)
  # Update the Toolkit itself from GitHub (main branch). Files are swapped as a whole directory,
  # so this running script keeps its old copy open and nothing is half-written.
  [[ "$EXTRA" =~ ^(check|apply)$ ]] || fail "invalid option"
  REPO="ravxvx/cyberpanel-wordpress-toolkit-pr"; BRANCH="main"
  TARGET="$(cd "$PLUGIN_DIR/.." && pwd)"           # /usr/local/CyberCP/wordpressToolkitPro
  [ -f "$TARGET/meta.xml" ] || fail "cannot find the installed plugin"
  cur="$(grep -o '<version>[^<]*' "$TARGET/meta.xml" | head -1 | sed 's/<version>//')"
  latest="$(curl -fsSL --max-time 20 "https://raw.githubusercontent.com/$REPO/$BRANCH/wordpressToolkitPro/meta.xml" 2>/dev/null | grep -o '<version>[^<]*' | head -1 | sed 's/<version>//')"
  [[ "$latest" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || fail "could not read the latest version from GitHub (no internet access from the server?)"
  newer=no
  if [ "$cur" != "$latest" ] && [ "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -1)" = "$latest" ]; then newer=yes; fi
  echo "UPD|$cur|$latest|$newer"
  if [ "$EXTRA" = check ]; then
    if [ "$newer" = yes ]; then
      echo "Version $latest is available (installed: $cur). What is new:"
      n=0
      while IFS= read -r line; do
        if [[ "$line" =~ ^##\ ([0-9]+(\.[0-9]+)+) ]]; then
          v="${BASH_REMATCH[1]}"
          [ "$(printf '%s\n%s\n' "$cur" "$v" | sort -V | tail -1)" = "$v" ] && [ "$v" != "$cur" ] || break
        fi
        [[ "$line" =~ ^#\ |^$ ]] && continue
        echo "CL|$line"; n=$((n+1)); [ "$n" -ge 30 ] && break
      done < <(curl -fsSL --max-time 20 "https://raw.githubusercontent.com/$REPO/$BRANCH/wordpressToolkitPro/CHANGELOG.md" 2>/dev/null)
    else
      echo "You have the newest version ($cur)."
    fi
    ok
  fi
  [ "$newer" = yes ] || { echo "Nothing to do - $cur is the newest version."; ok; }
  WORK="$(mktemp -d /root/.wptoolkit-update.XXXXXX)"; trap 'rm -rf "$WORK"' EXIT
  echo "== Downloading $latest from GitHub =="
  curl -fsSL --max-time 120 -o "$WORK/src.tar.gz" "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" || fail "download failed"
  tar -xzf "$WORK/src.tar.gz" -C "$WORK" || fail "the download is not a valid archive"
  NEW="$(find "$WORK" -mindepth 2 -maxdepth 2 -type d -name wordpressToolkitPro | head -1)"
  [ -n "$NEW" ] && [ -f "$NEW/meta.xml" ] && [ -f "$NEW/views.py" ] && [ -f "$NEW/bin/wptool.sh" ] && [ -f "$NEW/templates/wordpressToolkitPro/dashboard.html" ] || fail "the download does not contain a complete plugin"
  got="$(grep -o '<version>[^<]*' "$NEW/meta.xml" | head -1 | sed 's/<version>//')"
  [ "$got" = "$latest" ] || fail "version mismatch in the download ($got, expected $latest)"
  echo "== Checking the new files =="
  PY=/usr/local/CyberCP/bin/python; [ -x "$PY" ] || PY="$(command -v python3)"
  for f in "$NEW"/*.py; do "$PY" -m py_compile "$f" 2>&1 || fail "Python check failed for $(basename "$f") - nothing was changed"; done
  for f in "$NEW"/bin/*.sh; do bash -n "$f" || fail "shell check failed for $(basename "$f") - nothing was changed"; done
  find "$NEW" -name __pycache__ -type d -prune -exec rm -rf {} +
  echo "== Backing up $cur =="
  BK="/root/wptoolkit-$cur-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar -czf "$BK" -C "$(dirname "$TARGET")" "$(basename "$TARGET")" || fail "backup failed - nothing was changed"
  echo "Backup: $BK"
  echo "== Installing $latest =="
  STAGE="$TARGET.new.$$"; OLD="$TARGET.old.$$"
  cp -a "$NEW" "$STAGE" || fail "copy failed - nothing was changed"
  chown -R --reference="$TARGET" "$STAGE" 2>/dev/null
  mv "$TARGET" "$OLD" && mv "$STAGE" "$TARGET" || { [ -d "$OLD" ] && [ ! -d "$TARGET" ] && mv "$OLD" "$TARGET"; fail "switching the files failed - the old version was kept"; }
  rm -rf "$OLD"
  sh "$TARGET/post_install" 2>&1 | grep -v '^$' | tail -3
  echo "Toolkit updated: $cur -> $latest. The panel restarts in a few seconds - then reload the page (Ctrl+F5)."
  echo "To go back: rm -rf $TARGET && tar -xzf $BK -C $(dirname "$TARGET") && systemctl restart lscpd"
  ok ;;

esac
