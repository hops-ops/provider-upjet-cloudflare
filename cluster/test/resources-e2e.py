#!/usr/bin/env python3
"""Live tests for the namespaced Cloudflare resource families in a disposable cluster."""

import base64
import contextlib
import datetime
import email.parser
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

from render import render


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def request(url, headers=None, method="GET", data=None):
    req = urllib.request.Request(url, headers=headers or {}, method=method, data=data)
    try:
        with urllib.request.build_opener(NoRedirect()).open(req, timeout=12) as response:
            return response.status, response.read(), response.headers
    except urllib.error.HTTPError as error:
        return error.code, error.read(), error.headers


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def eventually(description, predicate, timeout=150):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if predicate():
                print(f"Verified {description}", flush=True)
                return
        except (urllib.error.URLError, TimeoutError):
            pass
        time.sleep(5)
    raise RuntimeError(f"Timed out waiting for {description}")


def expect_public(
    description, url, *, headers=None, expected=(200,), body=None, location=None, timeout=150, deny_access=False
):
    """Probe the actual edge with curl and an uncached URL, preserving useful error status."""
    last = "no response"

    def probe():
        nonlocal last
        separator = "&" if "?" in url else "?"
        target = f"{url}{separator}e2e={time.time_ns()}"
        # Access credentials are passed through stdin, never command arguments or logs.
        config = "".join(f"header = {json.dumps(key + ': ' + value)}\n" for key, value in (headers or {}).items())
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "body"
            header_file = Path(directory) / "headers"
            result = subprocess.run(
                [
                    "curl",
                    "--silent",
                    "--show-error",
                    "--max-time",
                    "10",
                    "--config",
                    "-",
                    "--output",
                    str(output),
                    "--dump-header",
                    str(header_file),
                    "--write-out",
                    "%{http_code}",
                    target,
                ],
                input=config,
                text=True,
                capture_output=True,
                check=False,
                timeout=15,
            )
            status = int(result.stdout.strip() or "0")
            if deny_access:
                require(not 200 <= status < 300, f"Unauthenticated Worker request succeeded (HTTP {status})")
            if result.returncode:
                last = f"curl exit {result.returncode} (HTTP {status})"
                return False
            content = output.read_bytes()
            headers_text = header_file.read_text(encoding="latin-1").strip().split("\n\n")[-1]
            response_headers = email.parser.Parser().parsestr(headers_text.split("\n", 1)[-1])
            error_codes = re.findall(rb"(?:error code|error)\s*[: ]?\s*(\d{4})", content, re.IGNORECASE)
            last = f"HTTP {status}, response bytes {len(content)}, Cloudflare errors {[c.decode() for c in error_codes[:3]]}"
            return (
                status in expected
                and (body is None or content == body)
                and (location is None or response_headers.get("Location") == location)
            )

    try:
        eventually(description, probe, timeout=timeout)
    except RuntimeError as error:
        raise RuntimeError(f"{error} ({last})") from None


class Suite:
    def __init__(self, namespace, credential_file, account, subdomain):
        self.namespace = namespace
        self.account = account
        self.subdomain = subdomain
        self.api_headers = {"Authorization": "Bearer " + json.loads(Path(credential_file).read_text())["api_token"]}
        self.account_path = f"/accounts/{account}"
        self.cleanups = []

    def api(self, path, method="GET", expected=(200,)):
        status, body, _ = request("https://api.cloudflare.com/client/v4" + path, self.api_headers, method)
        try:
            document = json.loads(body)
        except ValueError:
            document = {}
        if status not in expected:
            codes = [error.get("code") for error in document.get("errors", [])] if isinstance(document, dict) else []
            raise RuntimeError(f"Cloudflare {method} {path}: HTTP {status}, error codes {codes}")
        return status, document

    def result(self, path):
        _, document = self.api(path)
        require(document.get("success"), f"Cloudflare API failed for {path}")
        return document["result"]

    def missing(self, path, worker=False):
        status, document = self.api(path, expected=(200, 400, 404))
        return status == 404 or (
            worker and status == 400 and any(e.get("code") == 10007 for e in document.get("errors", []))
        )

    def kubectl(self, *args, obj=None):
        # The command line contains no secret data. Credentials are passed on stdin.
        result = subprocess.run(
            ["kubectl", "-n", self.namespace, *args],
            input=json.dumps(obj) if obj is not None else None,
            text=True,
            capture_output=True,
            timeout=250,
            check=False,
        )
        if result.returncode:
            details = "secret operation failed" if obj and obj.get("kind") == "Secret" else result.stderr.strip()
            raise RuntimeError(f"kubectl {args[0]} failed: {details}")
        return result.stdout

    def apply(self, obj):
        self.kubectl("apply", "-f", "-", obj=obj)

    def get(self, resource):
        return json.loads(self.kubectl("get", resource, "-o", "json"))

    def patch(self, resource, patch):
        self.kubectl("patch", resource, "--type=merge", "--patch-file=/dev/stdin", obj=patch)

    def delete(self, resource):
        self.kubectl("delete", resource, "--ignore-not-found", "--timeout=120s")

    def ready(self, resource):
        try:
            for condition in ("Ready", "Synced"):
                self.kubectl("wait", resource, f"--for=condition={condition}", "--timeout=180s")
        except RuntimeError:
            conditions = self.get(resource).get("status", {}).get("conditions", [])
            for condition in conditions:
                # Include error status/codes without dumping provider responses or secrets.
                codes = re.findall(
                    r"\b(?:400|401|403|404|409|429|5[0-9]{2})\b",
                    condition.get("message", ""),
                )
                print(
                    f"{resource}: {condition['type']}={condition['status']} ({condition.get('reason', '')}), HTTP codes {codes}",
                    flush=True,
                )
            raise

    def remote_id(self, resource):
        obj = self.get(resource)
        identifier = obj.get("status", {}).get("atProvider", {}).get("id") or obj["metadata"].get(
            "annotations", {}
        ).get("crossplane.io/external-name")
        require(identifier, f"{resource} has no Cloudflare ID")
        return identifier

    def manifest(self, fixture, **values):
        return render(fixture, namespace=self.namespace, account=self.account, subdomain=self.subdomain, **values)

    def managed(self, obj, *, external=None, ready=True, remote=None, before_delete=None):
        group = obj["apiVersion"].split("/")[0]
        metadata = obj["metadata"]
        resource = f"{obj['kind'].lower()}.{group}/{metadata['name']}"
        if external is not None:
            metadata.setdefault("annotations", {})["crossplane.io/external-name"] = external

        def cleanup():
            if before_delete:
                before_delete()
            path = remote
            if callable(remote):
                # Readiness failed. Capture any assigned ID before removing the MR.
                try:
                    path = remote(self.remote_id(resource))
                    print(f"Recovery for {resource}: {path}", flush=True)
                except (RuntimeError, subprocess.TimeoutExpired) as error:
                    self.delete(resource)
                    raise RuntimeError(f"Could not verify remote deletion of {resource}: no ID available") from error
            if path:
                self.delete_and_verify(resource, path)
            else:
                self.delete(resource)

        self.cleanups.append((resource, cleanup))
        # Leave a recovery trail in the job log even if the runner stops mid-case.
        print(f"Applying {resource}", flush=True)
        self.apply(obj)
        if ready:
            self.ready(resource)
        if callable(remote):
            remote = remote(self.remote_id(resource))
        if remote:
            print(f"Recovery for {resource}: {remote}", flush=True)
        return resource

    def delete_and_verify(self, resource, path):
        def deleted():
            if "/cfd_tunnel/" in path:
                return self.tunnel_deleted(path)
            return self.missing(path, worker="/workers/scripts/" in path)

        try:
            self.delete(resource)
            eventually(f"remote deletion of {resource}", deleted)
        except Exception:
            # The test still fails if fallback cleanup is needed.
            if not deleted():
                self.api(
                    path.removesuffix("/settings"),
                    method="DELETE",
                    expected=(200, 202, 204, 404),
                )
                eventually(f"fallback deletion of {resource}", deleted)
            raise

    def deployment(self, obj):
        name = obj["metadata"]["name"]
        self.cleanups.append((name, lambda: self.delete(f"deployment/{name}")))
        self.apply(obj)
        self.kubectl("rollout", "status", f"deployment/{name}", "--timeout=180s")

    def worker(self, obj, ready=True):
        name = obj["metadata"]["name"]
        path = f"{self.account_path}/workers/scripts/{name}/settings"
        require(self.missing(path, worker=True), f"Worker {name} already exists")
        resource = self.managed(obj, ready=ready, remote=path)
        if ready:
            self.worker_source(name, obj["spec"]["forProvider"]["content"])
        return resource

    def worker_source(self, name, code):
        url = f"https://api.cloudflare.com/client/v4{self.account_path}/workers/scripts/{name}"
        status, content, _ = request(url, self.api_headers)
        print(
            f"Worker source inspection: HTTP {status}, declared source present: {code.encode() in content}", flush=True
        )

    def worker_url(self, name):
        return f"https://{name}.{self.subdomain}.workers.dev"

    def connection(self, name):
        secret = self.get(f"secret/{name}")
        return {key: base64.b64decode(value).decode() for key, value in secret["data"].items()}

    @contextlib.contextmanager
    def fixture(self):
        require(not self.cleanups, "previous fixture was not cleaned")
        try:
            yield
        finally:
            failures = []
            for name, action in reversed(self.cleanups):
                try:
                    action()
                except Exception as error:  # noqa: BLE001 - keep independent tests and cleanup running
                    failures.append(f"{name}: {error}")
            self.cleanups.clear()
            original = sys.exc_info()[1]
            prefix = f"{original}; " if original else ""
            require(not failures, prefix + "Cleanup failed: " + "; ".join(failures))

    def observe_account(self):
        account = self.result(self.account_path)
        resource = self.managed(self.manifest("account"))
        require(
            self.get(resource)["status"]["atProvider"]["name"] == account["name"],
            "account observation differs from API",
        )

    def kv(self):
        name = f"{self.namespace}-kv"
        base = f"{self.account_path}/storage/kv/namespaces"
        require(
            not any(item["title"] == name for item in self.result(base)),
            "test KV namespace already exists",
        )
        namespace = self.managed(self.manifest("kv/namespace"), remote=lambda uid: f"{base}/{uid}")
        uid = self.remote_id(namespace)
        key = self.managed(self.manifest("kv/key", namespace_id=uid))
        url = f"https://api.cloudflare.com/client/v4{base}/{uid}/values/probe"
        eventually(
            "KV creation and value",
            lambda: request(url, self.api_headers)[:2] == (200, b"first"),
        )
        self.patch(key, {"spec": {"forProvider": {"value": "second"}}})
        eventually("KV update", lambda: request(url, self.api_headers)[:2] == (200, b"second"))
        self.delete(key)
        eventually("KV deletion", lambda: request(url, self.api_headers)[0] == 404)

    def r2(self, zone=None):
        name = f"{self.namespace}-bucket"
        base = f"{self.account_path}/r2/buckets/{name}"
        require(self.missing(base), "test bucket already exists")

        bucket = self.managed(self.manifest("r2/bucket"), remote=base)
        self.patch(
            bucket,
            {
                "spec": {
                    "managementPolicies": [
                        "Observe",
                        "Create",
                        "Update",
                        "LateInitialize",
                    ]
                }
            },
        )
        self.delete(bucket)
        require(self.result(base)["name"] == name, "retained bucket disappeared")
        # The normal external name used by a retained bucket must be adoptable.
        self.cleanups.pop()
        bucket = self.managed(self.manifest("r2/bucket"), external=name, remote=base)
        require(self.result(base)["name"] == name, "adopted bucket differs")
        print("Verified retained R2 bucket adoption", flush=True)
        object_url = "https://api.cloudflare.com/client/v4" + base + "/objects/probe.txt"
        status, _, _ = request(object_url, {**self.api_headers, "Content-Type": "text/plain"}, "PUT", b"r2-probe")
        require(status in (200, 201), f"R2 object PUT returned HTTP {status}")
        self.cleanups.append(("R2 object", lambda: self.delete_object(object_url)))
        require(
            request(object_url, self.api_headers)[:2] == (200, b"r2-probe"),
            "R2 object read did not return uploaded content",
        )
        print("Verified R2 object write and read via API", flush=True)
        managed = self.managed(self.manifest("r2/managed-domain"))
        managed_path = base + "/domains/managed"
        managed_host = self.result(managed_path)["domain"]
        expect_public("R2 managed domain serves object", f"https://{managed_host}/probe.txt", body=b"r2-probe")
        self.patch(managed, {"spec": {"forProvider": {"enabled": False}}})
        eventually(
            "R2 managed domain disabled",
            lambda: self.result(managed_path)["enabled"] is False,
        )
        if zone is not None:
            zone_id, zone_name = zone
            host = f"e2e-{self.namespace.removeprefix('hops-cf-')}-r2.{zone_name}"
            path = base + "/domains/custom/" + host
            self.managed(self.manifest("r2/custom-domain", host=host, zone_id=zone_id), remote=path)
            domain_status = {}

            def domain_active():
                nonlocal domain_status
                domain_status = self.result(path).get("status") or {}
                return domain_status.get("ownership") == "active" and domain_status.get("ssl") == "active"

            try:
                eventually("R2 custom domain ownership and SSL activation", domain_active, timeout=600)
            except RuntimeError as error:
                raise RuntimeError(
                    f"{error} (ownership={domain_status.get('ownership')}, SSL={domain_status.get('ssl')})"
                ) from None
            expect_public("R2 custom domain serves object", f"https://{host}/probe.txt", body=b"r2-probe", timeout=360)
        worker = f"{self.namespace}-storage"
        self.worker(self.manifest("r2/worker"))
        self.managed(self.manifest("workers/subdomain", name=worker))
        expect_public("R2 Worker binding reads object", self.worker_url(worker), body=b"r2-probe")

    def delete_object(self, url):
        status, _, _ = request(url, self.api_headers, "DELETE")
        require(status in (200, 204, 404), f"R2 object DELETE returned HTTP {status}")
        eventually("R2 object deletion", lambda: request(url, self.api_headers)[0] == 404)

    def private_worker(self):
        name = f"{self.namespace}-private"
        for path in (
            "/cfd_tunnel",
            "/access/apps",
            "/access/service_tokens",
            "/connectivity/directory/services",
        ):
            items = self.result(self.account_path + path)
            require(
                not any(isinstance(item, dict) and item.get("name") in (name, name + "-access") for item in items),
                f"Test resource already exists at {path}",
            )
        hostname = f"origin.{self.namespace}.svc.cluster.local"
        # An in-cluster origin has no public endpoint and needs no external compute.
        self.deployment(self.manifest("private/origin"))
        self.apply(self.manifest("private/service"))
        self.cleanups.append(("origin service", lambda: self.delete("service/origin")))

        def origin_reachable():
            try:
                return (
                    self.kubectl("exec", "deployment/origin", "--", "wget", "-qO-", f"http://{hostname}:8080/")
                    == "private-origin"
                )
            except RuntimeError:
                return False

        eventually("private origin reachable inside kind", origin_reachable)
        self.apply(self.manifest("private/tunnel-secret", tunnel_secret=base64.b64encode(os.urandom(32)).decode()))
        self.cleanups.append(("tunnel-input", lambda: self.delete("secret/tunnel-input")))
        tunnel = self.managed(
            self.manifest("private/tunnel"), remote=lambda uid: f"{self.account_path}/cfd_tunnel/{uid}"
        )
        tunnel_id = self.remote_id(tunnel)
        creds = self.connection("tunnel-credentials")
        require(
            creds.get("tunnel_id") == tunnel_id and json.loads(creds["credentials.json"])["TunnelID"] == tunnel_id,
            "tunnel connection details mismatch",
        )
        self.deployment(self.manifest("private/connector", tunnel_id=tunnel_id))
        directory = self.managed(
            self.manifest("private/directory-service"),
            remote=lambda uid: f"{self.account_path}/connectivity/directory/services/{uid}",
        )
        require(
            self.get(directory)["spec"]["forProvider"]["host"]["resolverNetwork"]["tunnelId"] == tunnel_id,
            "tunnel reference resolved incorrectly",
        )
        access = name + "-access"
        worker_path = f"{self.account_path}/workers/scripts/{name}/settings"
        worker = self.manifest("private/worker")
        script = self.worker(worker, ready=False)
        self.kubectl("wait", script, "--for=condition=Synced=False", "--timeout=90s")
        require(
            self.missing(worker_path, worker=True),
            "Worker uploaded before Access application was ready",
        )
        usage = f"usages.protection.crossplane.io/{access}"

        def release_access():
            # A direct Cloudflare DELETE bypasses Usage admission. Keep Access
            # if either the controller could recreate the script or it is live.
            require(
                not self.kubectl("get", script, "--ignore-not-found", "-o", "name").strip()
                and self.missing(worker_path, worker=True),
                f"Retaining Access application {access}: could not confirm deletion of {name}",
            )
            self.delete(usage)  # May already be garbage-collected with the script.

        try:
            token = self.managed(
                self.manifest("private/token"), remote=lambda uid: f"{self.account_path}/access/service_tokens/{uid}"
            )
            application = self.managed(
                self.manifest("private/application"),
                remote=lambda uid: f"{self.account_path}/access/apps/{uid}",
                before_delete=release_access,
            )
            self.apply(self.manifest("private/usage"))
            self.kubectl("wait", usage, "--for=condition=Ready", "--timeout=90s")
        finally:
            # Remove the Worker before its policy and token during cleanup.
            self.cleanups[:] = [c for c in self.cleanups if c[0] != script] + [
                (script, lambda: self.delete_and_verify(script, worker_path))
            ]
        self.ready(script)
        self.worker_source(name, worker["spec"]["forProvider"]["content"])
        self.managed(self.manifest("private/subdomain"))
        url = self.worker_url(name)
        expect_public(
            "unauthenticated Worker request denied", url + "/access", expected=(302, 401, 403), deny_access=True
        )
        credentials = self.connection("access-credentials")
        headers = {
            "CF-Access-Client-Id": credentials["client_id"],
            "CF-Access-Client-Secret": credentials["client_secret"],
        }
        expect_public("Access service token authenticates", url + "/access", headers=headers, body=b"access-probe")
        token_obs = self.get(token)["status"]["atProvider"]
        require(
            "clientSecretVersion" not in self.get(token)["spec"]["forProvider"],
            "rotation version was late-initialized",
        )
        require(
            token_obs.get("clientSecretVersion") is not None,
            "service token did not report a rotation version",
        )
        expiry = (
            (datetime.datetime.now(datetime.UTC) + datetime.timedelta(minutes=5)).isoformat().replace("+00:00", "Z")
        )
        self.patch(
            token,
            {
                "spec": {
                    "forProvider": {
                        "clientSecretVersion": token_obs["clientSecretVersion"] + 1,
                        "previousClientSecretExpiresAt": expiry,
                    }
                }
            },
        )
        eventually(
            "rotated service token published",
            lambda: (
                self.connection("access-credentials").get("client_secret")
                not in (None, "", credentials["client_secret"])
            ),
        )
        rotated = self.connection("access-credentials")
        expect_public(
            "rotated token authenticates",
            url + "/access",
            headers={"CF-Access-Client-Id": rotated["client_id"], "CF-Access-Client-Secret": rotated["client_secret"]},
            body=b"access-probe",
        )
        expect_public(
            "rotated token can reach private origin",
            url,
            headers={"CF-Access-Client-Id": rotated["client_id"], "CF-Access-Client-Secret": rotated["client_secret"]},
            body=b"private-origin",
        )
        require(self.remote_id(application), "Access application identity missing")

    def tunnel_deleted(self, path):
        status, document = self.api(path, expected=(200, 404))
        return status == 404 or bool(document.get("result", {}).get("deleted_at"))

    def zone(self):
        name = os.environ.get("CLOUDFLARE_TEST_ZONE_NAME")
        uid = os.environ.get("CLOUDFLARE_TEST_ZONE_ID")
        if not name and not uid:
            print(
                "Zone-dependent cases skipped: configure CLOUDFLARE_TEST_ZONE_NAME or CLOUDFLARE_TEST_ZONE_ID",
                flush=True,
            )
            return None
        if uid:
            zone = self.result(f"/zones/{uid}")
        else:
            zones = self.result("/zones?" + urllib.parse.urlencode({"name": name, "account.id": self.account}))
            require(
                len(zones) == 1,
                "configured test zone was not found in the test account",
            )
            zone = zones[0]
        require(
            zone["account"]["id"] == self.account and (not name or zone["name"] == name),
            "test zone/account mismatch",
        )
        require(
            zone["status"] == "active",
            "the test zone must be active for HTTPS and DNS verification",
        )
        return zone["id"], zone["name"]

    def dns_routes_rulesets(self, zone):
        zone_id, zone_name = zone
        host = f"e2e-{self.namespace.removeprefix('hops-cf-')}.{zone_name}"
        base = f"/zones/{zone_id}"
        require(
            not self.result(base + "/dns_records?" + urllib.parse.urlencode({"name": host})),
            "test DNS hostname already exists",
        )
        txt = self.managed(
            self.manifest("zone/txt", host=host, zone_id=zone_id), remote=lambda uid: f"{base}/dns_records/{uid}"
        )
        txt_path = f"{base}/dns_records/{self.remote_id(txt)}"
        require(
            self.result(txt_path)["content"].strip('"') == "first",
            "DNS TXT record differs",
        )

        def dns_value(value):
            url = "https://cloudflare-dns.com/dns-query?" + urllib.parse.urlencode({"name": host, "type": "TXT"})
            status, body, _ = request(url, {"Accept": "application/dns-json"})
            return status == 200 and any(
                a.get("data", "").strip('"') == value for a in json.loads(body).get("Answer", [])
            )

        eventually("TXT record resolves externally", lambda: dns_value("first"))
        self.patch(txt, {"spec": {"forProvider": {"content": "second"}}})
        eventually(
            "DNS TXT update",
            lambda: self.result(txt_path)["content"].strip('"') == "second",
        )
        eventually("updated TXT record resolves externally", lambda: dns_value("second"))
        self.managed(
            self.manifest("zone/address", host=host, zone_id=zone_id), remote=lambda uid: f"{base}/dns_records/{uid}"
        )
        worker = self.namespace + "-route"
        self.worker(self.manifest("zone/worker"))
        self.managed(self.manifest("workers/subdomain", name=worker))
        expect_public("inline Worker response", self.worker_url(worker), body=b"route-probe")

        route = self.managed(
            self.manifest("zone/route", host=host, zone_id=zone_id),
            remote=lambda uid: f"{base}/workers/routes/{uid.split('/')[-1]}",
        )
        route_id = self.remote_id(route).split("/")[-1]
        route_path = f"{base}/workers/routes/{route_id}"
        url = f"https://{host}"
        require(self.result(route_path)["script"] == worker, "Cloudflare Route points at a different Worker")
        expect_public("HTTPS through Worker Route", url + "/probe", body=b"route-probe")
        self.patch(
            route,
            {
                "spec": {
                    "managementPolicies": [
                        "Observe",
                        "Create",
                        "Update",
                        "LateInitialize",
                    ]
                }
            },
        )
        self.delete(route)
        require(
            self.result(route_path)["pattern"] == host + "/*",
            "retained Route disappeared",
        )
        self.cleanups.pop()
        self.managed(
            self.manifest("zone/route", host=host, zone_id=zone_id), external=f"{zone_id}/{route_id}", remote=route_path
        )
        expect_public("adopted Route still serves HTTPS", url + "/probe", body=b"route-probe")
        # Phase entrypoints are singleton zone resources. Never overwrite one
        # that existed before the test, including on a shared test zone.
        self.ruleset(
            base,
            self.manifest("zone/redirect", zone_id=zone_id, host=host),
            lambda: expect_public(
                "redirect through Ruleset", url + "/redirect", expected=(302,), location=url + "/target"
            ),
        )
        self.ruleset(
            base,
            self.manifest("zone/block", zone_id=zone_id, host=host),
            lambda: expect_public("block through Ruleset", url + "/block", expected=(403,)),
        )

    def ruleset(self, base, obj, verify):
        phase = obj["spec"]["forProvider"]["phase"]
        phase_path = f"{base}/rulesets/phases/{phase}/entrypoint"
        if not self.missing(phase_path):
            print(
                f"Skipped {phase}: the zone already has an entrypoint ruleset",
                flush=True,
            )
            return
        self.managed(obj, remote=lambda uid: f"{base}/rulesets/{uid}")
        verify()


def main():
    suite = Suite(*sys.argv[1:])
    failures = []
    try:
        zone = suite.zone()
    except Exception as error:  # noqa: BLE001 - keep independent tests and cleanup running
        failures.append(f"Test zone: {error}")
        zone = None
    cases = [
        ("Account observation", suite.observe_account),
        ("KV lifecycle", suite.kv),
        ("R2 lifecycle", lambda: suite.r2(zone)),
        ("Private Worker lifecycle", suite.private_worker),
    ]
    if zone:
        cases.append(("DNS, Routes and Rulesets", lambda: suite.dns_routes_rulesets(zone)))
    for description, test in cases:
        print(f"\nRunning {description}", flush=True)
        try:
            with suite.fixture():
                test()
        except Exception as error:  # noqa: BLE001 - keep independent tests and cleanup running
            failures.append(f"{description}: {error}")
            print(f"FAILED {description}: {error}", file=sys.stderr, flush=True)
        else:
            print(f"PASSED {description}", flush=True)
    require(not failures, "\n".join(failures))


if __name__ == "__main__":
    main()
