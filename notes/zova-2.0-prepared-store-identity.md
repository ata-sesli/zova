# Prepared transactions: store identity and promotion (#407)

Decision (2026-12-12): a ZPREP v1 member record's 16-byte store identity is
a domain-separated 128-bit digest of the store's full 32-byte store ID and
its replication incarnation (option b). The algorithm, encoding and test
vectors are specified in `docs/storage-compatibility.md` (prepared
transactions section) and implemented by `cwal.storeIdentity`.

## What it guards

A resolution re-reads each member's store ID and incarnation in its
declared transaction and compares the digest with the recorded one: every
write member for a commit, the lowest write member for an abort. A mismatch
returns `ProtocolViolation`, applies nothing, and keeps the sidecar and the
hold (`Stats.identity_mismatches`). Main records the zero sentinel and is
covered by the installation identity (device and inode) in the header.

## Requirement for R4/R5 (promotion), not implemented in P5

A member's incarnation changes when replication restarts it: a promotion
that mints a new history, and a history remint (`remintHistory`). After
such a change, an outstanding prepare no longer matches and neither its
commit nor its abort can resolve. That refusal is the right defensive
behavior for an unverified transition, but it is not the intended result
of a successful promotion: R5 requires outstanding prepares to stay
resolvable.

A promotion or remint with outstanding prepares therefore needs a
verified, crash-safe identity transition:

- It verifies, for each outstanding sidecar, that the member at each
  recorded slot is the recorded store at the recorded old incarnation
  (the old digest matches) and that its base identity still holds.
- It records the transition durably (old incarnation to new, per member)
  before the new incarnation takes effect, so a crash on either side
  leaves either the old identity valid or the transition recorded.
- A resolution after the transition accepts the old digest only through
  that record. The authoritative old incarnation comes from that record
  (or from the replication state the promotion read), never from the
  sidecar's identity field, which is a one-way digest.
- Identities are never regenerated from whichever store occupies a slot.
  The base-identity check and the repeated-promotion guarantees stay.

Until that exists, refusing a remint or promotion while prepares are
outstanding (as enabling replication already is) would be the
conservative alternative; that choice belongs to the R4/R5 work.
