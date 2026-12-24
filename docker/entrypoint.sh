#!/bin/bash
# Generates bnetserver.conf / worldserver.conf from the .dist files on every start
# (same keys as contrib/linux/configure_server.sh), then starts the requested server.
#
# Usage: entrypoint.sh worldserver|bnetserver|<any command>
set -euo pipefail

ROOT=/opt/trinitycore
ETC="$ROOT/etc"
CERTS="$ROOT/certs"
OVERRIDES="$ROOT/overrides"

: "${DB_HOST:=mysql}"
: "${DB_PORT:=3306}"
: "${DB_USER:=trinity}"
: "${DB_PASSWORD:?DB_PASSWORD must be set}"
: "${PUBLIC_ADDRESS:=127.0.0.1}"
: "${REALM_LOCAL_ADDRESS:=127.0.0.1}"
: "${REALM_LOCAL_SUBNET_MASK:=255.255.255.0}"
: "${REALM_NAME:=Forever}"
: "${REALM_ID:=70}"
# The realms are on 1.60.1.71091 (Battle.net's 2026-11-24 update, the build the launcher installs; its build_info row
# is the core's auth update 2026_11_24_91; sql/everlake/2026_11_24_92_auth_realms_71091.sql). Clients on the builds
# before it keep seeing and joining them: 70790 (what the launcher installed first, a frozen test copy, a player who
# hasn't updated), 70862 (Battle.net's 2026-11-07 update), 70888 (2026-11-10), 70938 (2026-11-13), 70959 (2026-11-17,
# the realms' build before) and 71037 (2026-11-20; build_info: core auth update 2026_11_20_70). The build after it is let
# in too: 71139 (2026-11-25, its files differ from 71091 by two item records the core's hotfix file 2026_11_26_00
# carries; build_info: core auth update 2026_11_26_01) and 71309 (2026-12-05, the same game data as 71139; its login needs
# the core's ProtobufJSON unknown-field skip; build_info: core auth update 2026_12_06_01) and 71346 (2026-12-09, the first
# raids: 84 tables change rows, no layout or map file; build_info: core auth update 2026_12_09_00) and 71427 (after
# 2026-12-12: 65 tables change rows, no layout or map file; build_info: core auth update 2026_12_15_00) and 71542
# (2026-12-18; build_info: core auth update 2026_12_18_95) and 71619 (2026-12-23: 76 tables change rows against 71427,
# no layout or map file; build_info: core auth update 2026_12_23_95). The realms stay on 71091 until every image in use lets 71091 in
# (a realm move moves every realm of the shared login database). They use the same
# table layouts and map files, and message numbers are chosen per connection from the client's build. bnetserver and
# every worldserver accept these builds too (Realm.AlsoAcceptBuilds, comma-separated). An image without 70959 in this
# list turns 70959 clients away once the realms have moved, until it is replaced.
ALSO_ACCEPT_BUILDS="70790,70862,70888,70938,70959,71037,71139,71309,71346,71427,71542,71619"
# Realm 1's world port. 8085 by default; another one when the host already runs a server on 8085 (e.g. beside Evermore)
: "${WORLD_PORT:=8085}"
: "${LOGIN_HOSTNAME:=trinity.actual.battle.net}"
# The login server's certificate chain and key, in $CERTS: scripts/gen-certs.sh's by default, or a real certificate
# for LOGIN_HOSTNAME (e.g. Let's Encrypt's fullchain.pem and privkey.pem, see docs/client-connection.md)
: "${CERT_FILE:=forever.cert.pem}"
: "${KEY_FILE:=forever.key.pem}"

# setkey <file> <key> <value>: replaces "key = ..." or appends it when the .dist has no such line
# (awk + ENVIRON, so passwords containing & \ | / are written verbatim)
setkey() {
    local file="$1" tmp
    tmp="$(mktemp)"
    K="$2" V="$3" awk '
        BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"]; found = 0 }
        index($0, k) == 1 && substr($0, length(k) + 1) ~ /^[ \t]*=/ { print k " = " v; found = 1; next }
        { print }
        END { if (!found) { print ""; print k " = " v } }
    ' "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

# apply_overrides <conf> <name>: "Key = Value" lines from overrides/<name>.conf win over everything
apply_overrides() {
    local file="$1" src="$OVERRIDES/$2.conf" line key value
    [ -f "$src" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        key="$(echo "${line%%=*}" | xargs)"
        value="$(echo "${line#*=}" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
        setkey "$file" "$key" "$value"
    done < "$src"
    echo "[entrypoint] applied overrides from $src"
}

db_info() { echo "\"${DB_HOST};${DB_PORT};${DB_USER};${DB_PASSWORD};$1\""; }

mysql_q() {
    MYSQL_PWD="$DB_PASSWORD" mysql -h"$DB_HOST" -P"$DB_PORT" -u"$DB_USER" -N -B -e "$1"
}

wait_for_mysql() {
    echo "[entrypoint] waiting for MySQL at ${DB_HOST}:${DB_PORT}..."
    until mysql_q "SELECT 1" >/dev/null 2>&1; do sleep 2; done
}

# DBC.Locale: DBC_LOCALE if set, else the first language folder found in data/dbc (the client's language)
dbc_locale() {
    local name="${DBC_LOCALE:-}" i
    local -a names=(enUS koKR frFR deDE zhCN zhTW esES esMX ruRU none ptBR itIT)
    if [ -z "$name" ]; then
        if [ -d "$ROOT/data/dbc/enUS" ]; then
            name=enUS
        else
            name="$(ls "$ROOT/data/dbc" 2>/dev/null | head -n1)"
        fi
    fi
    for i in "${!names[@]}"; do
        [ "${names[$i]}" = "$name" ] && { echo "$i"; return; }
    done
    echo 0
}

configure_worldserver() {
    local f="$ETC/worldserver.conf"
    cp "$ETC/worldserver.conf.dist" "$f"
    setkey "$f" LoginDatabaseInfo     "$(db_info auth)"
    setkey "$f" WorldDatabaseInfo     "$(db_info world)"
    setkey "$f" CharacterDatabaseInfo "$(db_info characters)"
    setkey "$f" HotfixDatabaseInfo    "$(db_info hotfixes)"
    setkey "$f" RealmID 70
    setkey "$f" WorldServerPort "$WORLD_PORT"
    setkey "$f" Expansion 0
    setkey "$f" BindIP '"0.0.0.0"'
    setkey "$f" DataDir "\"$ROOT/data\""
    setkey "$f" LogsDir "\"$ROOT/logs\""
    setkey "$f" SourceDirectory '"/src/TrinityCore"'
    setkey "$f" MySQLExecutable '"/usr/bin/mysql"'
    # no auth key is known for the Forever builds (70790 to 71139): the core skips only the digest check
    setkey "$f" Network.SkipBuildAuthKeyCheck 1
    setkey "$f" Network.EnterEncryptedModeRegionGroup 8
    setkey "$f" Realm.CfgContentSetID 137
    setkey "$f" Realm.SuperDistrictID 2
    setkey "$f" Updates.EnableDatabases 15
    setkey "$f" Updates.AutoSetup 1
    setkey "$f" DBC.Locale "$(dbc_locale)"
    setkey "$f" mmap.enablePathFinding "${MMAP_PATHFINDING:-0}"
    # PACKET_LOG=1: every world packet in logs/World.pkt (diagnostics only, grows quickly; read with scripts/pkt-dump.py)
    if [ "${PACKET_LOG:-0}" = 1 ]; then
        setkey "$f" PacketLogFile '"World.pkt"'
    fi
    # ~1 million harmless DB warnings per start: file only, not console
    setkey "$f" Logger.sql.sql 5,DBErrors
    setkey "$f" Ra.Enable 0
    # SOAP: used by the account website, reachable only on the internal Docker network (port never published)
    if [ "${SOAP_ENABLED:-0}" = 1 ]; then
        setkey "$f" SOAP.Enabled 1
        setkey "$f" SOAP.IP '"0.0.0.0"'
        setkey "$f" SOAP.Port 7878
    else
        setkey "$f" SOAP.Enabled 0
    fi
    # same gameplay settings as the repack
    setkey "$f" Classic.GuildFinder 1
    setkey "$f" Classic.Shop.Enabled 1
    # Adventure Guide (Shift-J) open: dungeon and raid bosses and loot. Live Forever closes it (game rule 42,
    # EncounterJournalDisabled = 1), and the client then leaves the button off the micro menu; Everlake opens it on purpose.
    setkey "$f" Classic.AdventureGuide 1
    setkey "$f" AccountInstancesPerHour 5
    # Every primary profession on one character (live Forever allows 2; Everlake exception, 11). Characters already
    # in the world get the extra points at their next login (InitPrimaryProfessions reads this key on load).
    setkey "$f" MaxPrimaryTradeSkill 11
    # Dynamic respawns: open-world combat creatures (the core's spawn groups 901035/901036, Karrz 0.1.37) come back
    # faster when a zone holds more players, bots included (rates and floors: RESPAWN_* in .env, set by the compose files).
    setkey "$f" Respawn.DynamicMode 1
    setkey "$f" PlayerSave.Stats.MinLevel 1
    # At character select a client asks this worldserver for another ruleset's realm (the ruleset picker): it checks the
    # client's build like bnetserver does, so it needs the same extra builds, or a 70790 client finds no realm there.
    setkey "$f" Realm.AlsoAcceptBuilds "\"$ALSO_ACCEPT_BUILDS\""
    apply_overrides "$f" worldserver
    configure_playerbots
}

# Bots (WoW Forever Bots, src/modules/PlayerbotV2): the build installs playerbot.conf.dist and its active defaults
# (zz-forever-bots.conf: world bots, auction house bot, raid bots, bot logging; zz-forever-lfg.conf: dungeon finder
# fill) into etc/worldserver.conf.d. worldserver reads a config folder's files in the order the filesystem lists them,
# not by name, so .dist (world bots off) could be read after zz-forever-bots.conf (on) and win. Merge them into one
# file instead, in a fixed order: the .dist, the zz-* files by name, then overrides/playerbot.conf; the last value of
# a key wins (one file, since a key twice in one file is an error). worldserver reads that folder (BOT_CONF_DIR).
BOT_CONF_DIR="$ETC/worldserver.conf.d.everlake"
configure_playerbots() {
    local dir="$ETC/worldserver.conf.d" files=()
    rm -rf "$BOT_CONF_DIR"
    [ -f "$dir/playerbot.conf.dist" ] || return 0
    files+=("$dir/playerbot.conf.dist")
    while IFS= read -r f; do files+=("$f"); done < <(find "$dir" -maxdepth 1 -name 'zz-*.conf' | sort)
    [ -f "$OVERRIDES/playerbot.conf" ] && files+=("$OVERRIDES/playerbot.conf")
    mkdir -p "$BOT_CONF_DIR"
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*[A-Za-z][A-Za-z0-9_.]*[[:space:]]*=/ {
            i = index($0, "="); k = substr($0, 1, i - 1); v = substr($0, i + 1)
            gsub(/^[ \t]+|[ \t]+$/, "", k); gsub(/^[ \t]+|[ \t]+$/, "", v)
            if (!(k in val)) order[++n] = k
            val[k] = v
        }
        END { print "[worldserver]"; for (j = 1; j <= n; j++) print order[j] " = " val[order[j]] }
    ' "${files[@]}" > "$BOT_CONF_DIR/playerbot.conf"
    echo "[entrypoint] bot settings: $(($(wc -l < "$BOT_CONF_DIR/playerbot.conf") - 1)) keys from ${files[*]##*/}"
    grep -E '^Playerbot\.World\.(Enable|MaxBots) ' "$BOT_CONF_DIR/playerbot.conf" | sed 's/^/[entrypoint]   /' || true
}

# IMAGE_TAG (compose: the tag this container was started as). A PTR tag, ptr-<core commit>-<world data commit or none>
# and, since 2026-11-14, -<revision of this repository's own files in the image> (tools/ci/image-rev.sh),
# promises what the image holds; /opt/trinitycore/image-build.env says what it was built from. They differ when the
# wrong app built the tag first: the everlake app builds a missing image from its own build args, and the PTR app then
# finds that image and runs it too. Say so loudly at every start. Images from before image-build.env: the bot check only.
check_image_build() {
    local tag="${IMAGE_TAG:-}" info="$ROOT/image-build.env" core="" wd="" bots="" rev="" want_core want_wd want_rev problems=()
    # `live` (scripts/promote.sh moves it to the image the PTR ran) names no build: say what this one was built from
    if [ "$tag" = live ]; then
        if [ -f "$info" ]; then
            echo "[entrypoint] image live: core $(sed -n 's/^TC_COMMIT=//p' "$info"), world data" \
                "$(sed -n 's/^WORLD_DATA_COMMIT=//p' "$info" | sed 's/^$/none/'), bots $(sed -n 's/^PLAYERBOTS=//p' "$info")," \
                "Everlake files $(sed -n 's/^IMAGE_REV=\(..*\)$/\1/p' "$info" | grep . || echo unknown)"
        fi
        [ -f "$ETC/worldserver.conf.d/playerbot.conf.dist" ] \
            || echo "[entrypoint] ERROR: image live has no bots: promote a PTR image (scripts/promote.sh, README, PTR)"
        return 0
    fi
    [[ "$tag" == ptr-* ]] || return 0
    [ -f "$ETC/worldserver.conf.d/playerbot.conf.dist" ] || problems+=("it has no bots (built without PLAYERBOTS=1)")
    if [ -f "$info" ]; then
        core="$(sed -n 's/^TC_COMMIT=//p' "$info")"
        wd="$(sed -n 's/^WORLD_DATA_COMMIT=//p' "$info")"
        bots="$(sed -n 's/^PLAYERBOTS=//p' "$info")"
        rev="$(sed -n 's/^IMAGE_REV=//p' "$info")"
        if [[ "$tag" =~ ^ptr-([0-9a-f]{40})(-([0-9a-f]{40}|none))?(-([0-9a-f]{8}))?$ ]]; then
            want_core="${BASH_REMATCH[1]}"
            want_wd="${BASH_REMATCH[3]:-}"
            want_rev="${BASH_REMATCH[5]:-}"
            [ "$want_wd" = none ] && want_wd=""
            [ "$core" = "$want_core" ] || problems+=("its core is ${core:-unknown}, the tag says $want_core")
            [ -z "${BASH_REMATCH[2]}" ] || [ "$wd" = "$want_wd" ] \
                || problems+=("its world data is ${wd:-none}, the tag says ${want_wd:-none}")
            [ -z "$want_rev" ] || [ "$rev" = "$want_rev" ] \
                || problems+=("its Everlake files are revision ${rev:-unknown}, the tag says $want_rev")
        fi
        [ "$bots" = 1 ] || [ "${#problems[@]}" -gt 0 ] || problems+=("it was built with PLAYERBOTS=${bots:-unset}")
    fi
    [ "${#problems[@]}" -gt 0 ] || { echo "[entrypoint] image $tag: built from what its tag says"; return 0; }
    echo "[entrypoint] ERROR: image $tag is not the PTR build its tag names:"
    printf '[entrypoint]   %s\n' "${problems[@]}"
    echo "[entrypoint] Another app built it first. Remove that tag (docker image rm everlake-trinitycore:$tag),"
    echo "[entrypoint] start the everlake-ptr app so it builds the image, then restart this one (README, PTR)."
}

# The bots' shared database (PLAYERBOT_DB, default `playerbot`; the worldserver's Playerbot.SharedDatabase must name the
# same one): docker/mysql-init creates `playerbot` on a new MySQL volume, docker/mysql-init/02-playerbot.sh on an
# existing one, scripts/ptr-setup.sh the PTR's `playerbot_ptr`. Its schema and static data (names, templates, dungeon
# routes) are loaded here once, as the TrinityCore user; the module applies its own migrations (sql/playerbot_v2) when
# worldserver starts. Bots also need the navigation meshes (mmaps) and MMAP_PATHFINDING=1, or they stand still.
prepare_playerbot_db() {
    local sql=/src/TrinityCore/sql/playerbot_shared db="${PLAYERBOT_DB:-playerbot}"
    [ -f "$sql/playerbot_shared_schema.sql" ] || return 0
    # SHOW DATABASES lists only the databases this user has rights on
    if [ "$(mysql_q "SHOW DATABASES LIKE '$db'")" != "$db" ]; then
        echo "[entrypoint] ERROR: database '$db' is missing or not granted to ${DB_USER}."
        echo "[entrypoint] Existing MySQL volume: run docker/mysql-init/02-playerbot.sh once (README, Bots); PTR: scripts/ptr-setup.sh."
        exit 1
    fi
    if [ "$(mysql_q "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db'")" = "0" ]; then
        echo "[entrypoint] loading the bots' schema and static data into $db (once)..."
        # the schema file names its database (CREATE DATABASE / USE `playerbot`): load it under ours
        sed -E "s/^(CREATE DATABASE .*|USE )\`playerbot\`/\1\`$db\`/" "$sql/playerbot_shared_schema.sql" \
            | MYSQL_PWD="$DB_PASSWORD" mysql -h"$DB_HOST" -P"$DB_PORT" -u"$DB_USER"
        MYSQL_PWD="$DB_PASSWORD" mysql -h"$DB_HOST" -P"$DB_PORT" -u"$DB_USER" "$db" < "$sql/playerbot_shared_data.sql"
        echo "[entrypoint] $db ready"
    fi
    if [ "${MMAP_PATHFINDING:-0}" != 1 ] || [ ! -d "$ROOT/data/mmaps" ]; then
        echo "[entrypoint] WARNING: bots need mmaps in the data folder and MMAP_PATHFINDING=1, or they cannot walk (README, Bots)."
    fi
}

configure_bnetserver() {
    local f="$ETC/bnetserver.conf"
    cp "$ETC/bnetserver.conf.dist" "$f"
    setkey "$f" LoginDatabaseInfo "$(db_info auth)"
    setkey "$f" BindIP '"0.0.0.0"'
    setkey "$f" LoginREST.ExternalAddress "$LOGIN_HOSTNAME"
    setkey "$f" LoginREST.LocalAddress "$LOGIN_HOSTNAME"
    setkey "$f" CertificatesFile "\"$CERTS/$CERT_FILE\""
    setkey "$f" PrivateKeyFile "\"$CERTS/$KEY_FILE\""
    setkey "$f" LogsDir "\"$ROOT/logs\""
    setkey "$f" Realm.CfgContentSetID 137
    setkey "$f" Realm.SuperDistrictID 2
    setkey "$f" Realm.AlsoAcceptBuilds "\"$ALSO_ACCEPT_BUILDS\""
    apply_overrides "$f" bnetserver
}

check_data() {
    local missing=0 d
    for d in dbc maps vmaps; do
        [ -d "$ROOT/data/$d" ] || { echo "[entrypoint] ERROR: $ROOT/data/$d is missing"; missing=1; }
    done
    [ -f "$ROOT/data/vmaps/GameObjectModels.dtree" ] || { echo "[entrypoint] ERROR: vmaps/GameObjectModels.dtree is missing"; missing=1; }
    if [ "$missing" = 1 ]; then
        echo "[entrypoint] Extract dbc, gt, maps, vmaps (cameras) from the client and put them in ./data (see README)."
        exit 1
    fi
}

check_certs() {
    if [ ! -f "$CERTS/$CERT_FILE" ] || [ ! -f "$CERTS/$KEY_FILE" ]; then
        echo "[entrypoint] ERROR: $CERTS/$CERT_FILE and $KEY_FILE are required (CERTS_DIR, CERT_FILE, KEY_FILE)."
        echo "[entrypoint] Generate them with ./scripts/gen-certs.sh, or use a real certificate (docs/client-connection.md)."
        exit 1
    fi
}

# CLIENT_BUILD (e.g. 70450): accepts a client build newer than the branch supports (experimental).
# Written as the last sql/custom/auth file, so worldserver's updater applies it (and re-applies it when the value
# changes) before the realm list and build list are loaded.
OVERRIDE_SQL=/src/TrinityCore/sql/custom/auth/2099_12_31_99_auth_client_build_override.sql
write_client_build_override() {
    if [ -z "${CLIENT_BUILD:-}" ]; then
        rm -f "$OVERRIDE_SQL"
        return 0
    fi
    if ! [[ "$CLIENT_BUILD" =~ ^[0-9]+$ ]]; then
        echo "[entrypoint] ERROR: CLIENT_BUILD must be a number (e.g. 70450), got '$CLIENT_BUILD'"
        exit 1
    fi
    cat > "$OVERRIDE_SQL" <<SQL
-- Generated by the Docker entrypoint from CLIENT_BUILD (experimental, not from the forever branch)
DELETE FROM \`build_info\` WHERE \`build\`=${CLIENT_BUILD};
INSERT INTO \`build_info\` (\`build\`,\`majorVersion\`,\`minorVersion\`,\`bugfixVersion\`,\`hotfixVersion\`) VALUES
(${CLIENT_BUILD},1,60,1,NULL);
UPDATE \`realmlist\` SET \`gamebuild\`=${CLIENT_BUILD} WHERE \`id\` IN (70,71,72,73);
SQL
    echo "[entrypoint] CLIENT_BUILD=${CLIENT_BUILD}: realm build override written (experimental)"
}

# bnetserver reads auth.build_info only when it starts, and the rows come from sql/custom/auth files that worldserver's
# updater applies (bnetserver runs no updates). Started together, bnetserver could load the build list before e.g. the
# row of a new build (70938, say) exists and turn those clients away until its next restart. So wait until every custom auth file in this
# image is in auth.updates; after AUTH_UPDATES_WAIT seconds (default 600) start anyway and say which are missing.
wait_for_auth_updates() {
    local f have waited=0 limit="${AUTH_UPDATES_WAIT:-600}" list=""
    [[ "$limit" =~ ^[0-9]+$ ]] || { echo "[entrypoint] AUTH_UPDATES_WAIT must be a number of seconds, got '$limit': using 600"; limit=600; }
    local -a names=()
    for f in /src/TrinityCore/sql/custom/auth/*.sql; do
        [ -e "$f" ] || continue
        # the CLIENT_BUILD file is written by worldserver's entrypoint in its own container, never in this one
        [ "$f" = "$OVERRIDE_SQL" ] && continue
        f="$(basename "$f")"
        names+=("$f")
        list="${list:+$list,}'${f//\'/\'\'}'"
    done
    [ "${#names[@]}" -gt 0 ] || return 0
    echo "[entrypoint] waiting for worldserver to apply the ${#names[@]} custom auth updates (the build list)..."
    until [ "$(mysql_q "SELECT COUNT(DISTINCT name) FROM auth.updates WHERE name IN ($list)" 2>/dev/null || echo 0)" = "${#names[@]}" ]; do
        if [ "$waited" -ge "$limit" ]; then
            echo "[entrypoint] WARNING: custom auth updates still missing after ${limit}s, starting anyway:"
            for f in "${names[@]}"; do
                have="$(mysql_q "SELECT COUNT(*) FROM auth.updates WHERE name = '${f//\'/\'\'}'" 2>/dev/null || echo 0)"
                [ "$have" = 0 ] && echo "[entrypoint]   $f"
            done
            echo "[entrypoint] Restart bnetserver once worldserver has applied them, or clients of a new build are refused."
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done
    echo "[entrypoint] custom auth updates applied (${#names[@]})"
}

# The realm row is created by the auth updates that worldserver applies on its first start.
update_realmlist() {
    echo "[entrypoint] waiting for realm ${REALM_ID} in auth.realmlist (worldserver creates it on first start)..."
    until [ "$(mysql_q "SELECT COUNT(*) FROM auth.realmlist WHERE id=${REALM_ID}" 2>/dev/null || echo 0)" = "1" ]; do
        sleep 5
    done
    mysql_q "UPDATE auth.realmlist SET name='${REALM_NAME//\'/\'\'}', address='${PUBLIC_ADDRESS}', \
        localAddress='${REALM_LOCAL_ADDRESS}', localSubnetMask='${REALM_LOCAL_SUBNET_MASK}', port=${WORLD_PORT} \
        WHERE id=${REALM_ID}"
    echo "[entrypoint] realm ${REALM_ID}: address=${PUBLIC_ADDRESS} localAddress=${REALM_LOCAL_ADDRESS} port=${WORLD_PORT}"
}

# SQL errors go to logs/DBErrors.log only (about a million harmless ones per start), so an abort over a database
# error ("Your database structure is not up to date", MySQLConnection.cpp) shows nothing on the console. worldserver
# empties the file when it starts: print how the previous run's ended first, so the log viewer has it.
show_last_sql_errors() {
    local f="$ROOT/logs/DBErrors.log"
    [ -s "$f" ] || return 0
    echo "[entrypoint] the previous run's last SQL errors (logs/DBErrors.log):"
    tail -n 15 "$f" | cut -c1-400 | sed 's/^/[entrypoint]   /'
}

# worldserver overwrites Server.log at every start, which lost the log of the stop before it: whether the players were
# saved ("Shutdown: N players saved") and where a stop that failed got to. The run before stays as Server.previous.log.
# Auction house bot prices: TradeSkillMaster's public WoW Forever data (region-wide market values, updated daily) into
# world.auctionhousebot_market_price, which the bot reads when the worldserver starts (AuctionHouseBot.Vanilla.MarketPrices
# in the core's zz-forever-bots.conf). TSM's terms: each server fetches it itself, at most once per update (the script asks
# only for a newer file than its cache, kept in the ahbot-cache volume), and the data is never committed or republished.
# AHBOT_TSM_REGION: us (default) or eu; off skips it. Any failure (no network, TSM down, an old image) only logs a line:
# the bot then uses the prices the table already has, or its value curve.
import_tsm_prices() {
    local region="${AHBOT_TSM_REGION:-us}" script="$ROOT/contrib/ahbot/tsm_market_prices.py" cache="$ROOT/ahbot-cache"
    local db=world sql
    [ "$region" = off ] && return 0
    [ "${TC_AUCTION_HOUSE_BOT_SELLER_ENABLED:-1}" = 0 ] && return 0
    if [ ! -f "$script" ] || ! command -v python3 >/dev/null; then
        echo "[entrypoint] TSM auction prices: no import script or python3 in this image, skipped"
        return 0
    fi
    # the PTR names its own world database (TC_WORLD_DATABASE_INFO "host;port;user;password;world_ptr")
    [ -n "${TC_WORLD_DATABASE_INFO:-}" ] && db="${TC_WORLD_DATABASE_INFO##*;}"
    if [ "$(mysql_q "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db' AND table_name='auctionhousebot_market_price'" 2>/dev/null)" != 1 ]; then
        echo "[entrypoint] TSM auction prices: $db has no auctionhousebot_market_price table yet (the next start fills it)"
        return 0
    fi
    mkdir -p "$cache"
    sql="$(mktemp)"
    if timeout 180 python3 -I "$script" --region "$region" --cache "$cache/tsm-forever-$region-items.csv" > "$sql" \
        && MYSQL_PWD="$DB_PASSWORD" mysql -h"$DB_HOST" -P"$DB_PORT" -u"$DB_USER" "$db" < "$sql"; then
        echo "[entrypoint] TSM auction prices: $db.auctionhousebot_market_price updated ($region)"
    else
        echo "[entrypoint] TSM auction prices: import failed, the auction house bot keeps the prices it has"
    fi
    rm -f "$sql"
}

keep_previous_server_log() {
    local f="$ROOT/logs/Server.log"
    [ -s "$f" ] || return 0
    mv -f "$f" "$ROOT/logs/Server.previous.log" 2>/dev/null \
        || echo "[entrypoint] could not keep the last run's Server.log as Server.previous.log"
}

case "${1:-worldserver}" in
    worldserver)
        shift || true
        show_last_sql_errors
        keep_previous_server_log
        check_image_build
        configure_worldserver
        write_client_build_override
        check_data
        wait_for_mysql
        prepare_playerbot_db
        import_tsm_prices
        # worldserver looks for its config folder in the working directory (bin/worldserver.conf.d), not beside
        # worldserver.conf, so without this the bots' settings were never read (World.Enable=0 at start)
        conf_d=()
        [ -d "$BOT_CONF_DIR" ] && conf_d=(--config-dir "$BOT_CONF_DIR")
        exec "$ROOT/bin/worldserver" -c "$ETC/worldserver.conf" "${conf_d[@]}" "$@"
        ;;
    bnetserver)
        shift || true
        configure_bnetserver
        check_certs
        wait_for_mysql
        update_realmlist
        wait_for_auth_updates
        exec "$ROOT/bin/bnetserver" -c "$ETC/bnetserver.conf" "$@"
        ;;
    *)
        exec "$@"
        ;;
esac
