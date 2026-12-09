// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IRootHolderRegistry {
    function account(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId)
        external
        view
        returns (address);
}

interface IRootHolderToken {
    function ownerOf(uint256 tokenId) external view returns (address);
}

/**
 * @title RootHolder
 * @notice The address at the top of a token's ownership: the token's owner or, while that owner is
 * itself a token-bound account (ERC-6551) of `implementation` in `registry`, the owner of that
 * account's token, and so on. A Tokenbound account takes its permissions from this address.
 * Zero when a token on the way does not exist on this chain, or when its contract does not give
 * its owner within `OWNER_OF_GAS`.
 */
library RootHolder {
    /// An ERC-6551 account's code: a minimal proxy (45 bytes), then its salt, chain id, token contract and token id.
    uint256 private constant ACCOUNT_CODE_SIZE = 173;
    /// The most accounts looked through; deeper ownership has no root holder here.
    uint256 internal constant MAX_DEPTH = 16;
    /// The most gas one `ownerOf` call gets.
    uint256 internal constant OWNER_OF_GAS = 100_000;

    function find(IRootHolderRegistry registry, address implementation, address tokenContract, uint256 tokenId)
        internal
        view
        returns (address holder)
    {
        holder = _ownerOf(tokenContract, tokenId);
        for (uint256 i; i < MAX_DEPTH; i++) {
            if (holder.code.length != ACCOUNT_CODE_SIZE) return holder;
            (address impl, bytes32 salt, uint256 chainId, address boundContract, uint256 boundId) = _context(holder);
            if (impl != implementation || impl.code.length == 0) return holder;
            if (registry.account(impl, salt, chainId, boundContract, boundId) != holder) return holder;
            holder = chainId == block.chainid ? _ownerOf(boundContract, boundId) : address(0);
        }
        return address(0);
    }

    /// What an ERC-6551 account's code names: its implementation and the token it is bound to.
    function _context(address account)
        private
        view
        returns (address impl, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId)
    {
        bytes memory code = new bytes(ACCOUNT_CODE_SIZE);
        assembly ("memory-safe") {
            extcodecopy(account, add(code, 32), 0, 173)
            impl := shr(96, mload(add(code, 42)))
            salt := mload(add(code, 77))
            chainId := mload(add(code, 109))
            tokenContract := and(mload(add(code, 141)), 0xffffffffffffffffffffffffffffffffffffffff)
            tokenId := mload(add(code, 173))
        }
    }

    /// The token's owner, or zero when the call fails, uses more than `OWNER_OF_GAS`, or does not
    /// answer with an address. Only the first 32 bytes of the answer are read.
    function _ownerOf(address tokenContract, uint256 tokenId) private view returns (address) {
        if (tokenContract.code.length == 0) return address(0);
        bytes memory data = abi.encodeCall(IRootHolderToken.ownerOf, (tokenId));
        bool ok;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            ok := staticcall(OWNER_OF_GAS, tokenContract, add(data, 32), mload(data), 0x00, 0x20)
            size := returndatasize()
            word := mload(0x00)
        }
        if (!ok || size < 32 || word >> 160 != 0) return address(0);
        return address(uint160(word));
    }
}
