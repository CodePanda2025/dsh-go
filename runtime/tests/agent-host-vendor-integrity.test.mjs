// Local artifact/provenance integrity checks; a TUI checkout is not needed.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const bundle = 'agent-backends.mjs';
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const pinned = 'fefdbe9c4cb0f621e82a9ca26359c7c3082472c5';
const recordedPatch = 'runtime/lib/vendor-agent-backends-patches/acp-catalog-4367.patch';
const variants = ['agent-host', 'bridge/dsh-go-bridge'];
const readTargets = () => variants.map(variant => {
  const root = new URL(`../${variant}/lib/vendor/agent-backends/`, import.meta.url);
  const bytes = readFileSync(new URL(bundle, root));
  const manifestBytes = readFileSync(new URL('manifest.json', root));
  return { variant, bytes, manifestBytes, manifest: JSON.parse(manifestBytes) };
});

test('vendored backend bundles and manifests are identical and their actual bytes match', () => {
  const [host, bridge] = readTargets();
  assert.ok(host.bytes.equals(bridge.bytes), 'bundled runtime mirrors differ');
  assert.ok(host.manifestBytes.equals(bridge.manifestBytes), 'vendor manifest mirrors differ');
  for (const { variant, bytes, manifest } of [host, bridge]) {
    assert.equal(manifest.files[bundle].bytes, bytes.length, `${variant}: byte length`);
    assert.equal(manifest.files[bundle].sha256, sha256(bytes), `${variant}: physical bundle SHA-256`);
  }
});

test('vendored source patch provenance is retained and its actual bytes match', () => {
  for (const { variant, manifest } of readTargets()) {
    if (manifest.commit === pinned) {
      assert.equal(manifest.sourcePatch?.path, recordedPatch, `${variant}: pinned source patch required`);
    }
    if (manifest.sourcePatch === undefined) continue;
    const patch = manifest.sourcePatch;
    assert.equal(patch.base, manifest.commit, `${variant}: source patch base`);
    assert.match(patch.path, /^runtime\/lib\/vendor-agent-backends-patches\/[A-Za-z0-9._-]+\.patch$/);
    const bytes = readFileSync(new URL(`../../${patch.path}`, import.meta.url));
    assert.equal(patch.sha256, sha256(bytes), `${variant}: preserved source patch SHA-256`);
  }
});
