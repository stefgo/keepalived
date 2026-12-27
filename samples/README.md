# Sample check scripts

Check scripts (`vrrp_script`) that test a service on protocol level instead
of an open port only. They run inside the container and need nothing but the
tools of the image (BusyBox `nslookup`, `nc`, `od` and `ssl_client`).

| Script | Checks | Arguments |
|---|---|---|
| `check-dns-samba.sh` | BIND of a Samba AD domain controller returns the SRV record `_ldap._tcp.dc._msdcs.<realm>`, so the AD zone is readable | `REALM [SERVER] [PORT]`, default `127.0.0.1 53` |
| `check-dns-adguard.sh` | AdGuard Home resolves a name | `[SERVER] [PORT] [NAME]`, default `127.0.0.1 5300 example.com` |
| `check-ldap-samba.sh` | Samba answers an anonymous search for the root DSE on LDAP and LDAPS | `[HOST] [ldap:PORT \| ldaps:PORT ...]`, default `127.0.0.1 ldap:389 ldaps:636` |

Each script exits with 0 if the service answers, otherwise with 1 and one
line on stderr. It gives up after a few seconds at most.

## Installation

Copy the scripts into a directory next to `compose.yaml` and mount it:

```sh
mkdir scripts
cp samples/check-*.sh scripts/
sudo chown -R root:root scripts
sudo chmod 755 scripts scripts/*.sh
```

```yaml
    volumes:
      - ./scripts:/etc/keepalived/scripts:ro
```

Because of `enable_script_security`, the scripts and their directory must be
owned by root and must not be writable by anyone else; otherwise keepalived
disables the script. `check-ldap-samba.sh` must be executable, since it
runs itself again for every connection.

## Configuration

A virtual address for each service, with the check of its service:

```sh
VRRP_SCRIPT_1_NAME=chk_samba_dns
VRRP_SCRIPT_1_SCRIPT=/etc/keepalived/scripts/check-dns-samba.sh example.lan
VRRP_SCRIPT_1_INTERVAL=5
VRRP_SCRIPT_1_TIMEOUT=4
VRRP_SCRIPT_1_FALL=2
VRRP_SCRIPT_1_RISE=2
VRRP_SCRIPT_1_WEIGHT=-60

VRRP_SCRIPT_2_NAME=chk_adguard_dns
VRRP_SCRIPT_2_SCRIPT=/etc/keepalived/scripts/check-dns-adguard.sh 127.0.0.1 5300
VRRP_SCRIPT_2_INTERVAL=5
VRRP_SCRIPT_2_TIMEOUT=4
VRRP_SCRIPT_2_FALL=2
VRRP_SCRIPT_2_RISE=2
VRRP_SCRIPT_2_WEIGHT=-60

VRRP_SCRIPT_3_NAME=chk_samba_ldap
VRRP_SCRIPT_3_SCRIPT=/etc/keepalived/scripts/check-ldap-samba.sh
VRRP_SCRIPT_3_INTERVAL=8
VRRP_SCRIPT_3_TIMEOUT=7
VRRP_SCRIPT_3_FALL=2
VRRP_SCRIPT_3_RISE=2
VRRP_SCRIPT_3_WEIGHT=-60

VRRP_1_TRACK_SCRIPTS=chk_samba_dns
VRRP_2_TRACK_SCRIPTS=chk_adguard_dns
VRRP_3_TRACK_SCRIPTS=chk_samba_ldap
```

With the negative `WEIGHT`, a failed check lowers the priority by 60, so the
address moves to a peer whose check succeeds. If the check fails on every
host at the same time, e.g. AdGuard during an outage of its upstream
servers, the address stays where it is instead of disappearing.

## Check the local service

A check only helps if it reaches the service of its own host. The virtual
address is not suitable for this: while the peer holds it, the check would
test the peer and always succeed.

- **Samba** (`network_mode: host`): BIND and Samba also listen on
  `127.0.0.1`, the default of both Samba scripts. haproxy on the virtual LDAP
  address cannot be checked locally; the health check of the Samba container
  covers it.
- **AdGuard Home** in a bridge network: publish its DNS port on the loopback
  address in addition. Port 53 there is often taken already, e.g. by BIND of
  a domain controller on the same host, hence port 5300:

    ```yaml
        ports:
          - 127.0.0.1:5300:53/tcp
          - 127.0.0.1:5300:53/udp
    ```

## Notes

- `check-ldap-samba.sh` does not verify the certificate on LDAPS; it checks
  the service, not the certificate. The Global Catalog is checked with
  `ldap:3268 ldaps:3269`.
- The LDAP search needs no credentials and works with
  `ldap server require strong auth = yes` as well.
- Test the configured scripts inside the running container, including the
  permission check of `enable_script_security`:

    ```sh
    docker compose exec keepalived entrypoint.sh check
    ```

    `entrypoint.sh status` shows how keepalived itself currently rates them,
    see [Test check scripts](../README.md#test-check-scripts).
