/**
 * Guards the hand-maintained ABI mirrors of HandshakeReactive.getOrder()
 * against the canonical ABI emitted by forge. Plain Node, no dependencies.
 *
 * Run from the repo root: node scripts/check-abi-consistency.mjs
 */
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const EXPECTED = 'uint256'
const MIRRORS = [
  'api/src/indexer/onchain.ts',
  'ts/abis.ts',
  'ui/src/lib/contracts.ts',
]

/** Canonical type of getOrder().assetLockCount, read from the compiled contract. */
function canonicalType() {
  let stdout
  try {
    stdout = execFileSync('forge', ['inspect', 'HandshakeReactive', 'abi', '--json'], {
      cwd: root,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
      stdio: ['ignore', 'pipe', 'pipe'],
    })
  } catch (error) {
    const detail = (error.stderr || error.stdout || error.message || '').toString().trim()
    throw new Error(`could not run "forge inspect HandshakeReactive abi --json" from ${root}: ${detail}`)
  }
  let abi
  try {
    abi = JSON.parse(stdout)
  } catch {
    throw new Error('"forge inspect HandshakeReactive abi --json" did not return JSON')
  }
  const getOrder = abi.find((entry) => entry.type === 'function' && entry.name === 'getOrder')
  const component = getOrder?.outputs?.[0]?.components?.find((field) => field.name === 'assetLockCount')
  if (!component) throw new Error('forge ABI has no getOrder().assetLockCount component')
  return component.type
}

/** Type declared for assetLockCount in one mirror's hand-written TS ABI. */
function mirrorType(relativePath) {
  let source
  try {
    source = readFileSync(resolve(root, relativePath), 'utf8')
  } catch (error) {
    throw new Error(`${relativePath}: cannot read file (${error.message})`)
  }
  // Each mirror carries a flat object literal such as
  //   { name: 'assetLockCount', type: 'uint256' }
  // Match the whole object so a type property elsewhere in the file is ignored.
  const object = /\{[^{}]*\bname:\s*['"]assetLockCount['"][^{}]*\}/.exec(source)
  if (!object) throw new Error(`${relativePath}: no named assetLockCount ABI component found`)
  const type = /type:\s*['"]([^'"]+)['"]/.exec(object[0])
  if (!type) throw new Error(`${relativePath}: assetLockCount component has no type field`)
  return type[1]
}

function main() {
  const canonical = canonicalType()
  if (canonical !== EXPECTED) {
    throw new Error(
      `HandshakeReactive.getOrder().assetLockCount is ${canonical} in the forge ABI, expected ${EXPECTED}`,
    )
  }
  const failures = []
  for (const relativePath of MIRRORS) {
    try {
      const actual = mirrorType(relativePath)
      if (actual !== EXPECTED) {
        failures.push(`${relativePath}: assetLockCount is ${actual}, expected ${EXPECTED}`)
      }
    } catch (error) {
      failures.push(error.message)
    }
  }
  if (failures.length) {
    throw new Error(`ABI mirror mismatch (forge says ${EXPECTED}):\n  - ${failures.join('\n  - ')}`)
  }
  console.log(`ABI consistency OK: getOrder().assetLockCount is ${EXPECTED} in all three mirrors.`)
}

try {
  main()
} catch (error) {
  console.error(`check-abi-consistency: ${error.message}`)
  process.exit(1)
}
