# Off-site DB backup → Cloudflare R2

Nightly, after `/opt/bagchee/backup.sh` makes the local dump (02:00), `offsite-backup.sh`
(02:30) checks the dump, encrypts it and `api/.env` to a **public key**, and uploads both to
the client's own R2 bucket.

| Protection | How |
|---|---|
| Server is lost / disk dies | Copy lives in Cloudflare, not on the VPS |
| Server is hacked | Private key is never on the server → attacker can't read old backups. Bucket lock → the upload key can't delete them |
| Broken dump shipped silently | Script refuses dumps that are too small or don't list all tables |
| Job stops running | Optional `HC_URL` dead-man's-switch alerts if no success ping in a day |
| Bucket fills up | Lifecycle rule expires objects after 60 days (~4.3 GB, inside R2's free 10 GB) |

Layout in the bucket: `db/YYYY/MM/bagcheedb_YYYY-MM-DD.dump.gpg`, `env/YYYY/MM/api-env_YYYY-MM-DD.tar.gpg`.
Names are dated; the script never overwrites an existing object.

---

## 1. One-time: backup key (on Risav's Mac, not the server)

```bash
gpg --quick-gen-key "Bagchee Backups" default default never   # asks for a passphrase
gpg --list-keys --fingerprint "Bagchee Backups"                  # note the 40-char fingerprint
gpg --armor --export <FPR>             > bagchee-backup-public.asc    # safe to copy to the server
gpg --armor --export-secret-keys <FPR> > bagchee-backup-PRIVATE.asc   # SECRET
```

Store `bagchee-backup-PRIVATE.asc` + passphrase in a password manager, give the client a sealed
copy (so the business can recover without Risav), then delete the loose file.
**Without the private key + passphrase the backups are unreadable — by anyone.**

## 2. One-time: R2 (Cloudflare dashboard, account `5768d5bad9e94ab967dca7adb7030b55`)

Prerequisite: a payment card on the Cloudflare account (R2 won't enable without one; usage stays in the free tier).

1. R2 Object Storage → **Add R2 subscription** ($0).
2. **Create bucket** `bagchee-backups` (location: automatic).
3. Bucket → Settings → **Object lifecycle rules** → delete objects after **60 days**.
4. Bucket → Settings → **Bucket lock rules** → all objects, retain **30 days**.
5. R2 → **Manage API tokens** → Create → permission **Object Read & Write**, scoped to
   **only** `bagchee-backups`. Copy the Access Key ID, Secret Access Key and the S3 endpoint
   `https://5768d5bad9e94ab967dca7adb7030b55.r2.cloudflarestorage.com`.

## 3. One-time: server install (prod write: needs Risav's go)

```bash
# from the repo root on the Mac
scp ops/offsite-backup/offsite-backup.sh bagchee-backup-public.asc bagchee-vps:/root/
ssh bagchee-vps
apt-get install -y rclone
install -m 700 /root/offsite-backup.sh /opt/bagchee/offsite-backup.sh
gpg --import /root/bagchee-backup-public.asc

mkdir -p -m 700 /root/.config/rclone
cat > /root/.config/rclone/rclone.conf <<'EOF'
[r2]
type = s3
provider = Cloudflare
access_key_id = <ACCESS_KEY_ID>
secret_access_key = <SECRET_ACCESS_KEY>
endpoint = https://5768d5bad9e94ab967dca7adb7030b55.r2.cloudflarestorage.com
acl = private
no_check_bucket = true
EOF
chmod 600 /root/.config/rclone/rclone.conf

# config: copy offsite-backup.conf.example, fill GPG_RECIPIENT (+ HC_URL if used)
install -m 600 /dev/null /opt/bagchee/offsite-backup.conf && nano /opt/bagchee/offsite-backup.conf

/opt/bagchee/offsite-backup.sh          # first run (uploads today's dump)
rclone lsf -R r2:bagchee-backups        # see it

crontab -e   # add:
# 30 2 * * * /opt/bagchee/offsite-backup.sh >> /var/log/bagchee-offsite-backup.log 2>&1
```

## 4. Test restore (right after install, then monthly)

On the Mac (needs the private key; local Postgres running):

```bash
ops/offsite-backup/restore-from-r2.sh --via-ssh bagchee-vps --restore-db restoretest_prod
```

Downloads the latest backup through the server, decrypts it locally, restores it into a
throwaway DB, prints users / orders / products counts and the newest order date, then drops
the DB and deletes the decrypted dump. Compare the counts with live. Ends with
`RESTORE CHECK PASSED`.

## 5. Disaster restore (server gone)

1. Get the file: R2 dashboard → `bagchee-backups/db/…` → Download (or `--file` / local rclone).
2. `restore-from-r2.sh --file bagcheedb_<date>.dump.gpg --out bagcheedb.dump`
3. On the new server: create role `bagchee` + DB `bagcheedb`, then
   `pg_restore --no-owner --role=bagchee -d bagcheedb bagcheedb.dump`.
4. Decrypt the matching `env/…/api-env_<date>.tar.gpg` (`gpg -d … | tar -x`) → `/opt/bagchee/api/.env`.
5. Deploy API + UI (`deploy.sh`), restore Apache vhosts, re-point DNS in Cloudflare.

Not covered here: legacy book images under `/var/www/html/bagchee/assets/images` (22 GB+,
served live). New uploads are on Cloudinary.

## Monitoring

- Log: `/var/log/bagchee-offsite-backup.log`: every night ends with `OK <date>` or `FAILED: <reason>`.
- Optional: set `HC_URL` to a healthchecks.io (or similar) check with a 1-day period + grace,
  so a missed or failed night sends an email.
