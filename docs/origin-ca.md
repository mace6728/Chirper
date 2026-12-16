# Cloudflare Origin CA certificate

The site is served through Cloudflare (proxied DNS records, SSL/TLS mode **Full (strict)**).
Visitors see Cloudflare's own edge certificate, which Cloudflare renews automatically. The
connection between Cloudflare and the VM is protected by a **Cloudflare Origin CA**
certificate, which is valid for up to 15 years and therefore needs no renewal job.

> Origin CA certificates are trusted by Cloudflare only. Browsers will show a certificate
> warning if the DNS records are switched to "DNS only" (grey cloud). Keep them proxied.

## Why not Let's Encrypt on the origin?

The previous setup used a Let's Encrypt certificate (90 days). The certbot timer on the VM could
not renew it: it was configured to validate through nginx on the host (`nginx restart failed`),
while the site runs nginx in Docker. The certificate expired on 2026-06-06. Once nginx serves an
expired certificate, Cloudflare in Full (strict) mode answers every request with
**HTTP 526 (Invalid SSL certificate)**. Port 80 also redirects everything to HTTPS, which
makes HTTP-01 renewal harder than it needs to be.

## One-time setup

1. In the Cloudflare dashboard open the zone, then **SSL/TLS → Origin Server → Create
   Certificate**.
   - Private key type: ECC (or RSA 2048).
   - Hostnames: `sdc-cloud.me` and `*.sdc-cloud.me`.
   - Validity: 15 years.
2. Copy the certificate and the private key. **The private key is shown only once.**
3. On the VM, store them (root only for the key):

   ```bash
   sudo install -d -m 755 /etc/ssl/chirper-origin
   sudoedit /etc/ssl/chirper-origin/origin.pem   # paste the certificate
   sudoedit /etc/ssl/chirper-origin/origin.key   # paste the private key
   sudo chmod 644 /etc/ssl/chirper-origin/origin.pem
   sudo chmod 600 /etc/ssl/chirper-origin/origin.key
   ```

4. Deploy the new nginx configuration (push to `main`, or re-run the **Build and Deploy**
   workflow). Compose notices the changed volume and recreates the nginx container.
5. Verify on the VM:

   ```bash
   echo | openssl s_client -connect 127.0.0.1:443 -servername sdc-cloud.me 2>/dev/null \
     | openssl x509 -noout -issuer -enddate
   curl -sI https://sdc-cloud.me/ | head -3
   ```

   The issuer should be `CloudFlare Origin SSL Certificate Authority`, and the site should
   answer `200` instead of `526`.
6. Clean up the old Let's Encrypt setup if it is still there:

   ```bash
   sudo systemctl disable --now certbot.timer 2>/dev/null || true
   ```

## Monitoring

`.github/scripts/deploy-prod.sh` inspects the certificate nginx actually serves after every
deployment. It fails the deployment when the certificate is missing or expired, and prints a
warning when it expires within 30 days. It runs only during deployments, so it does not replace
continuous uptime or certificate monitoring.

## Rotating the certificate

Repeat steps 1-3 (overwrite the two files), then restart nginx:

```bash
docker compose -p chirper --env-file .env.production -f compose.prod.yaml restart nginx
```
