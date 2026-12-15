#!/usr/bin/env python3
"""Build Safe authorization batch and deployment manifest from a completed PoolsideFactory broadcast.

Uses only Python's standard library and cast. Never predicts addresses and never signs or submits transactions.
"""
import argparse
import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import urllib.request

SAFE = '0x45B220860A39f717Dc7daFF4fc08B69CB89d1cc9'
UTILS = '0x82e55aad6920e3fb97441772a4d3a22e332d6137'
VAULT = '0x4a315e98d87c049b92e31a677a4dec63f4ef8f7f'
MANAGER = '0xef1367c2b487233315fe14909a738c7517a41bed'
AUTOMATION = '0x3ec2e05000c0cf305ab5664391f888e92f12a23a'
AUTO_EXIT = '0x14af659621ea6b882b966ce07010dada722309cf'
NPM = '0x4857db576ee0e45f10525ec59527bfd10beec60b'
PREVIOUS_FACTORY = '0xa0389a0943e602832f1c2b8a33a3c5672eef5ea6'
# Canonical deterministic deployment proxy forge broadcasts CREATE2 through.
CREATE2_PROXY = '0x4e59b44847b379578588920ca78fbf26c0b4956c'


def create2_address(proxy, salt_hex, initcode_hex):
    init_hash = keccak('0x' + initcode_hex)
    packed = '0xff' + proxy[2:] + salt_hex + init_hash[2:]
    return '0x' + keccak(packed)[-40:]


def calldata(signature, *args):
    return subprocess.check_output(['cast', 'calldata', signature, *map(str, args)], text=True).strip()


def git_commit(repo_root):
    return subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo_root, text=True).strip()


def keccak(hex_data):
    return subprocess.check_output(['cast', 'keccak', hex_data], text=True).strip().lower()


def strip_metadata(code_hex):
    """Remove the solc CBOR metadata suffix so code sections compare equal."""""
    match = re.search(r'a2646970667358[0-9a-f]+0033$', code_hex)
    return code_hex[:match.start()] if match else code_hex


def verify_code_identity(repo_root, rpc, creations, block):
    """Prove deployed factory and linked library are the reviewed build, not just well-formed records.

    The reference build runs in an isolated worktree at the pinned commit with every
    recursive submodule checked out at its recorded revision, so all compiler inputs
    (src/, remappings, lib/ dependencies) are pinned by the commit itself. Any
    deploy-time deviation from the pinned inputs fails the comparison. Fail-closed.
    """
    if 'PoolsidePositionDeployer' not in creations:
        raise SystemExit('Broadcast does not contain the linked PoolsidePositionDeployer creation; it is required.')

    commit = git_commit(repo_root)
    with tempfile.TemporaryDirectory() as build_dir:
        subprocess.run(
            ['git', 'worktree', 'add', '--detach', build_dir, commit],
            cwd=repo_root, check=True, capture_output=True, text=True,
        )
        try:
            subprocess.run(
                ['git', 'submodule', 'update', '--init', '--recursive'],
                cwd=build_dir, check=True, capture_output=True, text=True,
            )
            submodule_revisions = subprocess.check_output(
                ['git', 'submodule', 'status', '--recursive'], cwd=build_dir, text=True
            ).strip().splitlines()
            subprocess.run(['forge', 'build', '--quiet'], cwd=build_dir, check=True)
            build_root = Path(build_dir)
            factory_art = json.loads((build_root / 'out/PoolsideFactory.sol/PoolsideFactory.json').read_text())
            library_art = json.loads(
                (build_root / 'out/PoolsidePositionDeployer.sol/PoolsidePositionDeployer.json').read_text()
            )
        finally:
            subprocess.run(
                ['git', 'worktree', 'remove', '--force', build_dir], cwd=repo_root, capture_output=True
            )

    factory_addr = creations['PoolsideFactory']['address']
    library_addr = creations['PoolsidePositionDeployer']['address']
    # All comparisons run on bare hex (no 0x) so offset math is unambiguous.
    factory_code = rpc('eth_getCode', [factory_addr, block]).removeprefix('0x').lower()
    library_code = rpc('eth_getCode', [library_addr, block]).removeprefix('0x').lower()

    # Library runtime: normalize its deployed self-address slot, then require a clean-build match.
    library_expected = library_art['deployedBytecode']['object'].removeprefix('0x').lower()
    library_normalized = library_code.replace(library_addr[2:], '0' * 40)
    if library_addr[2:] not in library_code:
        raise SystemExit('Linked library runtime does not contain its own address slot; unexpected build.')
    if strip_metadata(library_normalized) != strip_metadata(library_expected):
        raise SystemExit('Linked library runtime differs from the clean pinned build. Aborting handoff.')

    # Factory runtime: splice the library address at the artifact's link references,
    # then normalize constructor immutables before comparing code sections.
    deployed = factory_art['deployedBytecode']
    factory_expected = deployed['object'].removeprefix('0x').lower()
    link_refs = [(r['start'], r['length']) for libs in deployed.get('linkReferences', {}).values()
                 for refs in libs.values() for r in refs]
    if not link_refs:
        raise SystemExit('Factory artifact has no link references; cannot bind the library address.')
    for start, length in link_refs:
        offset = 2 * start
        factory_expected = factory_expected[:offset] + library_addr[2:] + factory_expected[offset + 2 * length:]
    factory_normalized = factory_code
    for immutable in (UTILS, VAULT, MANAGER, AUTOMATION, AUTO_EXIT, NPM):
        if immutable[2:] not in factory_code:
            raise SystemExit(f'Factory runtime does not contain expected immutable {immutable}; unexpected build.')
        factory_normalized = factory_normalized.replace(immutable[2:], '0' * 40)
    if strip_metadata(factory_normalized) != strip_metadata(factory_expected):
        raise SystemExit('Factory runtime differs from the clean pinned build (immutables normalized). Aborting handoff.')

    # Creation inputs, fetched independently from chain data (never from the record).
    # Initcode carries its own link references at different offsets than the runtime.
    init_link_refs = [(r['start'], r['length'])
                      for libs in factory_art['bytecode'].get('linkReferences', {}).values()
                      for refs in libs.values() for r in refs]
    if len(init_link_refs) != len(link_refs):
        raise SystemExit('Initcode link references differ from runtime link references; unexpected artifact.')
    library_init = library_art['bytecode']['object'].removeprefix('0x').lower()
    factory_init = factory_art['bytecode']['object'].removeprefix('0x').lower()
    for start, length in init_link_refs:
        offset = 2 * start
        factory_init = factory_init[:offset] + library_addr[2:] + factory_init[offset + 2 * length:]
    constructor = subprocess.check_output(
        ['cast', 'abi-encode', 'constructor(address,address,address,address)', UTILS, VAULT, AUTOMATION, AUTO_EXIT],
        text=True,
    ).strip().removeprefix('0x').lower()
    identity = {}
    for name, expected_input, code in (
        ('PoolsidePositionDeployer', library_init, library_code),
        ('PoolsideFactory', factory_init + constructor, factory_code),
    ):
        creation = creations[name]
        onchain_tx = rpc('eth_getTransactionByHash', [creation['transaction']])
        if onchain_tx is None:
            raise SystemExit(f'Creation transaction not found on chain for {name}.')
        tx_input = onchain_tx['input'].removeprefix('0x').lower()
        if creation.get('transactionType') == 'CREATE2':
            # Bind the creation to the deployed address: the transaction must target
            # the expected proxy, and CREATE2(proxy, salt, initcode) must derive it.
            if (onchain_tx.get('to') or '').lower() != CREATE2_PROXY:
                raise SystemExit(
                    f"CREATE2 creation for {name} targets {onchain_tx.get('to')}, "
                    f"not the deterministic deployment proxy {CREATE2_PROXY}. Aborting handoff."
                )
            salt, tx_input = tx_input[:64], tx_input[64:]
            derived = create2_address(CREATE2_PROXY, salt, tx_input)
            if derived.lower() != creation['address'].lower():
                raise SystemExit(
                    f"CREATE2 address derivation mismatch for {name}: proxy/salt/initcode derive "
                    f"{derived}, record claims {creation['address']}. Aborting handoff."
                )
        else:
            # Plain CREATE: the transaction must itself be a contract creation.
            if onchain_tx.get('to') is not None:
                raise SystemExit(
                    f"CREATE creation for {name} has a recipient ({onchain_tx.get('to')}); "
                    'a contract-creation transaction must not. Aborting handoff.'
                )
        expected = expected_input.lower()
        if name == 'PoolsideFactory':
            # Constructor arguments trail the creation code; bind them exactly.
            if not tx_input.endswith(constructor):
                raise SystemExit('Factory creation input has unexpected constructor arguments. Aborting handoff.')
            tx_code, expected_code = tx_input[:-len(constructor)], expected[:-len(constructor)]
        else:
            tx_code, expected_code = tx_input, expected
        # The solc metadata hash legitimately varies across build environments; the
        # behaviorally relevant binding is the code section plus constructor arguments.
        if strip_metadata(tx_code) != strip_metadata(expected_code):
            raise SystemExit(f'Creation code for {name} differs from the clean pinned build. Aborting handoff.')
        claimed_from = creation.get('from')
        if claimed_from and claimed_from.lower() != onchain_tx['from'].lower():
            raise SystemExit(
                f"Broadcaster mismatch for {name}: record claims {claimed_from}, chain shows {onchain_tx['from']}."
            )
        identity[name] = {
            'address': creation['address'],
            'extcodehash': keccak('0x' + code),
            'runtimeCodeMatchesCleanBuild': True,
            'creationCodeMatchesCleanBuild': True,
            'broadcaster': onchain_tx['from'].lower(),
        }
    identity['PoolsideFactory']['constructorArgsMatchCleanBuild'] = True
    identity['PoolsideFactory']['linkedLibrary'] = library_addr
    identity['PoolsidePositionDeployer']['linkedBy'] = factory_addr
    return commit, submodule_revisions, identity


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('broadcast', type=Path, help='Completed broadcast/DeployPoolsideFactory.s.sol/8453/run-latest.json')
    parser.add_argument('--out', type=Path, required=True, help='Output directory for Safe batch and deployment manifest')
    args = parser.parse_args()

    rpc_url = os.environ.get('BASE_RPC_URL')
    if not rpc_url and os.environ.get('ALCHEMY_API_KEY'):
        rpc_url = f"https://base-mainnet.g.alchemy.com/v2/{os.environ['ALCHEMY_API_KEY']}"
    if not rpc_url:
        raise SystemExit('Set BASE_RPC_URL or ALCHEMY_API_KEY before running.')

    def rpc(method, params):
        req = urllib.request.Request(
            rpc_url,
            json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}).encode(),
            {'Content-Type': 'application/json'},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                result = json.load(response)
        except Exception:
            raise SystemExit('RPC request failed; check Base RPC access. No output generated.') from None
        if 'error' in result:
            raise SystemExit(f"RPC returned an error: {result['error']}. No output generated.")
        return result['result']

    if int(rpc('eth_chainId', []), 16) != 8453:
        raise SystemExit('Expected Base chain 8453.')

    block = rpc('eth_blockNumber', [])
    block_num = int(block, 16)

    def read(address, signature, *call_args):
        return rpc('eth_call', [{'to': address, 'data': calldata(signature, *call_args)}, block])

    def address_word(raw):
        return '0x' + raw[-40:]

    def require_address(address, signature, expected, *call_args):
        actual = address_word(read(address, signature, *call_args))
        if actual.lower() != expected.lower():
            raise SystemExit(f'Unexpected {signature} on {address}: got {actual}, expected {expected}.')

    def require_bool(address, signature, expected, *call_args):
        actual = int(read(address, signature, *call_args), 16) != 0
        if actual != expected:
            raise SystemExit(f'Unexpected {signature} on {address}: got {actual}, expected {expected}.')

    record = json.loads(args.broadcast.read_text())
    txs = record.get('transactions', [])
    if not txs:
        raise SystemExit('Broadcast contains no transactions.')

    creations = {}
    for tx in txs:
        if not tx.get('hash'):
            raise SystemExit('Missing transaction hash: this is not a completed broadcast.')
        receipt = rpc('eth_getTransactionReceipt', [tx['hash']])
        if receipt is None or int(receipt['status'], 16) != 1:
            raise SystemExit(f"Pending or failed transaction {tx['hash']}. Resolve before generating Safe batch.")
        if tx.get('transactionType') in ('CREATE', 'CREATE2'):
            name = tx.get('contractName')
            if name not in ('PoolsideFactory', 'PoolsidePositionDeployer'):
                raise SystemExit(f'Unexpected contract creation in broadcast: {name}.')
            if name in creations:
                raise SystemExit(f'Ambiguous broadcast: multiple {name} creations.')
            if tx.get('transactionType') == 'CREATE2':
                # CREATE2 goes through the deterministic deployer proxy, so receipt.contractAddress is null.
                addr = tx.get('contractAddress')
                if not addr:
                    raise SystemExit(f'Missing CREATE2 contractAddress for {name}.')
            else:
                addr = receipt.get('contractAddress')
                if not addr or addr.lower() != tx['contractAddress'].lower():
                    raise SystemExit(f'Deployment address mismatch for {name}.')
            dep_block = int(receipt['blockNumber'], 16)
            if dep_block > block_num:
                raise SystemExit('Deployment is newer than validation block; rerun.')
            creations[name] = {
                'contract': name,
                'address': addr.lower(),
                'transaction': tx['hash'].lower(),
                'deploymentBlock': dep_block,
                'explorer': f'https://basescan.org/address/{addr}#code',
                'transactionType': tx.get('transactionType'),
                'from': (tx.get('transaction') or {}).get('from'),
            }

    if 'PoolsideFactory' not in creations:
        raise SystemExit('Broadcast does not contain a PoolsideFactory creation.')

    factory_addr = creations['PoolsideFactory']['address']
    for item in creations.values():
        if rpc('eth_getCode', [item['address'], block]) == '0x':
            raise SystemExit(f"Missing deployed bytecode for {item['contract']} at {item['address']}.")

    # Verify all live immutable bindings on the newly deployed PoolsideFactory.
    require_address(factory_addr, 'utils()', UTILS)
    require_address(factory_addr, 'vault()', VAULT)
    require_address(factory_addr, 'manager()', MANAGER)
    require_address(factory_addr, 'automation()', AUTOMATION)
    require_address(factory_addr, 'autoExit()', AUTO_EXIT)
    require_address(factory_addr, 'npm()', NPM)

    # Verify shared suite invariants and existing-factory continuity.
    require_bool(UTILS, 'vaults(address)', True, VAULT)
    require_address(AUTO_EXIT, 'owner()', SAFE)
    require_bool(AUTO_EXIT, 'operators(address)', True, PREVIOUS_FACTORY)

    already_authorized = int(read(AUTO_EXIT, 'operators(address)', factory_addr), 16) != 0
    if int(read(AUTOMATION, 'simpleRewardX64()'), 16) != (1 << 64) // 10:
        raise SystemExit('AutoRangeAndCompound simpleRewardX64 is not 10%.')

    # Bind factory AND linked-library code identity to the clean pinned build before
    # producing any authorization; a mismatch aborts the handoff.
    repo_root = Path(__file__).resolve().parents[1]
    identity_commit, submodule_revisions, code_identity = verify_code_identity(repo_root, rpc, creations, block)

    safe_tx = {
        'to': AUTO_EXIT,
        'value': '0',
        'data': calldata('setOperator(address,bool)', factory_addr, 'true'),
        'contractMethod': {
            'inputs': [
                {'internalType': 'address', 'name': 'operator', 'type': 'address'},
                {'internalType': 'bool', 'name': 'active', 'type': 'bool'},
            ],
            'name': 'setOperator',
            'payable': False,
        },
        'contractInputsValues': {
            'operator': factory_addr,
            'active': 'true',
        },
    }
    safe_batch = {
        'version': '1.0',
        'chainId': '8453',
        'createdAt': int(time.time() * 1000),
        'meta': {
            'name': 'Poolside: authorize new PoolsideFactory on AutoExit',
            'description': (
                f'Authorize replacement PoolsideFactory ({factory_addr}) bound to custody-fixed '
                f'Base Aero V3Utils ({UTILS}) as an operator on AutoExit ({AUTO_EXIT}). '
                f'Preserves previous PoolsideFactory ({PREVIOUS_FACTORY}) authorization for existing holders.'
            ),
            'txBuilderVersion': '1.18.0',
            'createdFromSafeAddress': SAFE,
        },
        'transactions': [safe_tx],
    }

    manifest = {
        'chainId': 8453,
        'deployedOn': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d'),
        'protocolSourceCommit': identity_commit,
        'codeIdentity': {
            'pinnedCommit': identity_commit,
            'referenceBuild': (
                'isolated git worktree at pinnedCommit with all recursive submodules at their '
                'recorded revisions, so every compiler input (src/, remappings, lib/) is pinned'
            ),
            'submoduleRevisions': submodule_revisions,
            'signerInstruction': (
                'Before signing, confirm each extcodehash equals the contract code hash shown by the '
                'explorer or `cast keccak $(cast code <address>)`, and that runtimeCodeMatchesCleanBuild '
                'and creationCodeMatchesCleanBuild are true for both contracts. Code sections are bound '
                'with the solc metadata hash normalized, since it legitimately varies across build '
                'environments; constructor arguments are bound exactly.'
            ),
            'contracts': code_identity,
        },
        'configurationCheckedAtBlock': block_num,
        'scope': 'Poolside only (replacement PoolsideFactory bound to custody-fixed Base Aero V3Utils); not a Revert app transaction target',
        'sharedProtocolManifest': 'base-aero-2026-11-05.json',
        'v3UtilsManifest': 'base-aero-2026-11-26.json',
        'contracts': [creations[name] for name in ('PoolsidePositionDeployer', 'PoolsideFactory') if name in creations],
        'bindings': {
            'utils': UTILS,
            'vault': VAULT,
            'manager': MANAGER,
            'automation': AUTOMATION,
            'autoExit': AUTO_EXIT,
            'npm': NPM,
        },
        'autoExitAuthorization': {
            'safe': SAFE.lower(),
            'authorizedAtCheckedBlock': already_authorized,
            'safeBatchFile': 'safe-authorize-poolside-factory.json',
        },
        'previousFactory': {
            'address': PREVIOUS_FACTORY,
            'utils': '0x2d26e210746e3e395827adb20caafe496bdae537',
            'autoExitAuthorizationPreservedAtCheckedBlock': True,
            'retainedForExistingPositions': True,
        },
    }

    args.out.mkdir(parents=True, exist_ok=True)
    safe_path = args.out / 'safe-authorize-poolside-factory.json'
    manifest_path = args.out / 'base-poolside-factory.json'
    safe_path.write_text(json.dumps(safe_batch, indent=2) + '\n')
    manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')
    print(f'Validated PoolsideFactory {factory_addr} at Base block {block_num}.')
    print('Code identity bound to clean build:')
    for name, entry in code_identity.items():
        print(f"  {name}: {entry['address']} extcodehash {entry['extcodehash']} (broadcaster {entry['broadcaster']})")
    print(f'Wrote Safe batch: {safe_path}')
    print(f'Wrote manifest:   {manifest_path}')
    if already_authorized:
        print('Note: factory is ALREADY authorized on AutoExit.')
    else:
        print(f'Next step: import {safe_path} into Base Safe {SAFE} and execute AutoExit.setOperator({factory_addr}, true).')


if __name__ == '__main__':
    main()
