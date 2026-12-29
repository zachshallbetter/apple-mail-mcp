#!/usr/bin/env python3
"""Hermetic rollout protocol rehearsal, NOT an installer or authorization verifier.

No production path argument, subprocess, network, permissions API or Mail access.
All booleans below are synthetic evidence for tests, never trusted production claims.
Actual ACP capabilities must be verified by the supported ACP client at the effect
boundary; this program cannot grant or perform deployment, migration or rollback.
"""
from dataclasses import dataclass, replace
from pathlib import Path
import sqlite3
import tempfile
import unittest


class Refused(Exception):
    pass


@dataclass(frozen=True)
class CapabilityFixture:
    action: str
    revision: str
    target: str
    verified: bool = False
    expired: bool = False

    def require(self, action, revision, target):
        if not self.verified or self.expired or (self.action, self.revision, self.target) != (action, revision, target):
            raise Refused("exact current verified capability required")


@dataclass(frozen=True)
class FenceFixture:
    old_processes: int = 1
    relaunch_disabled: bool = False
    os_denial_verified: bool = False
    distinct_writer_identity: bool = False
    events_settled: bool = False

    def require(self):
        if self.old_processes != 0 or not all((self.relaunch_disabled, self.os_denial_verified,
                                             self.distinct_writer_identity, self.events_settled)):
            raise Refused("retired writers or outstanding events not fenced")


@dataclass
class Rehearsal:
    revision: str = "synthetic-candidate"
    target: str = "synthetic-user/actions.sqlite"
    phase: str = "staged"
    writes_enabled: bool = False
    checkpoint: str = ""

    def quiesce(self, fence):
        if self.phase != "staged":
            raise Refused("unexpected phase")
        fence.require()
        self.phase = "quiesced"

    def backup(self, checkpoint):
        if self.phase != "quiesced" or not checkpoint:
            raise Refused("quiesced consistent checkpoint required")
        self.checkpoint = checkpoint
        self.phase = "backed_up"

    def migrate(self, capability, current_checkpoint):
        if self.phase != "backed_up" or current_checkpoint != self.checkpoint:
            raise Refused("backup boundary changed")
        capability.require("database.migrate", self.revision, self.target)
        # The actual Swift migration is tested in MailIndexTests, not reimplemented here.
        self.phase = "migrated"

    def activate(self, capability, fence, *, isolated_validation=False, signed_pair=False,
                 peer_protocol=False, checkpoint_matches=False):
        if self.phase != "migrated":
            raise Refused("migration not qualified")
        capability.require("production.deploy", self.revision, self.target)
        fence.require()  # Recheck immediately before enabling mutations; old processes may have respawned.
        if not all((isolated_validation, signed_pair, peer_protocol, checkpoint_matches)):
            raise Refused("activation evidence incomplete")
        self.phase = "active"
        self.writes_enabled = True

    def rollback(self, *, predecessor_schema=3):
        self.writes_enabled = False
        self.phase = "paused"
        # First journal rollout has no journal-aware predecessor. Never restore an older data snapshot.
        return "retain_current_store_and_fix_forward" if predecessor_schema < 5 else "retain_current_store_and_requalify_predecessor"

    def crash(self):
        self.writes_enabled = False
        self.phase = "paused"


def fence():
    return FenceFixture(0, True, True, True, True)


def grant(action):
    return CapabilityFixture(action, "synthetic-candidate", "synthetic-user/actions.sqlite", True)


def migrated():
    r = Rehearsal()
    r.quiesce(fence())
    r.backup("generation:revision")
    r.migrate(grant("database.migrate"), "generation:revision")
    return r


class UpgradeRehearsalTests(unittest.TestCase):
    def test_each_missing_fence_blocks_without_state_change(self):
        for name, value in (("old_processes", 1), ("relaunch_disabled", False),
                            ("os_denial_verified", False), ("distinct_writer_identity", False),
                            ("events_settled", False)):
            with self.subTest(name=name):
                r = Rehearsal()
                with self.assertRaises(Refused):
                    r.quiesce(replace(fence(), **{name: value}))
                self.assertEqual(r.phase, "staged")
                self.assertFalse(r.writes_enabled)

    def test_missing_stale_wrong_action_revision_and_target_capabilities_refuse(self):
        for change in ({"verified": False}, {"expired": True}, {"action": "local.test"},
                       {"revision": "different"}, {"target": "another-user/actions.sqlite"}):
            with self.subTest(change=change):
                r = Rehearsal()
                r.quiesce(fence())
                r.backup("generation:revision")
                with self.assertRaises(Refused):
                    r.migrate(replace(grant("database.migrate"), **change), "generation:revision")
                self.assertEqual(r.phase, "backed_up")
                self.assertFalse(r.writes_enabled)

    def test_changed_backup_checkpoint_blocks_migration(self):
        r = Rehearsal()
        r.quiesce(fence())
        r.backup("generation:1")
        with self.assertRaises(Refused):
            r.migrate(grant("database.migrate"), "generation:2")
        self.assertFalse(r.writes_enabled)

    def test_activation_rechecks_respawn_and_all_validation(self):
        good = dict(isolated_validation=True, signed_pair=True, peer_protocol=True, checkpoint_matches=True)
        for key in good:
            r = migrated()
            with self.subTest(missing=key), self.assertRaises(Refused):
                r.activate(grant("production.deploy"), fence(), **(good | {key: False}))
            self.assertFalse(r.writes_enabled)
        r = migrated()
        with self.assertRaises(Refused):
            r.activate(grant("production.deploy"), replace(fence(), old_processes=1), **good)
        self.assertFalse(r.writes_enabled)
        r.activate(grant("production.deploy"), fence(), **good)
        self.assertTrue(r.writes_enabled)

    def test_migration_capability_never_authorizes_activation(self):
        r = migrated()
        with self.assertRaises(Refused):
            r.activate(grant("database.migrate"), fence(), isolated_validation=True,
                       signed_pair=True, peer_protocol=True, checkpoint_matches=True)
        self.assertFalse(r.writes_enabled)

    def test_crash_at_every_phase_disables_writes(self):
        for phase in ("staged", "quiesced", "backed_up", "migrated", "active"):
            with self.subTest(phase=phase):
                r = Rehearsal(phase=phase, writes_enabled=(phase == "active"))
                r.crash()
                self.assertFalse(r.writes_enabled)
                self.assertEqual(r.phase, "paused")

    def test_first_rollout_rollback_never_reenables_old_writer(self):
        r = migrated()
        self.assertEqual(r.rollback(), "retain_current_store_and_fix_forward")
        self.assertFalse(r.writes_enabled)
        self.assertEqual(r.rollback(predecessor_schema=5), "retain_current_store_and_requalify_predecessor")
        self.assertFalse(r.writes_enabled)

    def test_sqlite_backup_and_rollback_keep_later_dispatch_receipts(self):
        with tempfile.TemporaryDirectory(prefix="mail-upgrade-rehearsal-") as temp:
            root = Path(temp)
            live = sqlite3.connect(root / "synthetic.sqlite")
            backup = sqlite3.connect(root / "snapshot.sqlite")
            try:
                live.execute("PRAGMA journal_mode=WAL")
                live.execute("CREATE TABLE receipt(id TEXT PRIMARY KEY, state TEXT)")
                live.commit()
                live.backup(backup)
                self.assertEqual(backup.execute("PRAGMA integrity_check").fetchone()[0], "ok")
                for status in ("dispatching", "uncertain", "verified"):
                    live.execute("INSERT INTO receipt VALUES (?,?)", (status, status))
                live.commit()
                r = migrated()
                r.rollback()
                self.assertEqual(live.execute("SELECT count(*) FROM receipt").fetchone()[0], 3)
                self.assertEqual(backup.execute("SELECT count(*) FROM receipt").fetchone()[0], 0)
                self.assertFalse(r.writes_enabled)
            finally:
                backup.close()
                live.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
