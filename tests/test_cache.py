"""The persistent cache: what is kept, for how long, and that live data never is."""
import json
import time

import pytest

from conftest import HLA


@pytest.fixture
def cache(ft, monkeypatch):
    from backend import cache as module
    monkeypatch.setattr(module, "DISABLED", False)
    monkeypatch.setattr(module, "STATS", {"hits": 0, "stored": 0})
    return module


def test_put_get_and_expiry(cache, monkeypatch):
    cache.put("k", "basketnews", {"a": [1, 2]}, keep=60)
    assert cache.get("k") == {"a": [1, 2]}
    later = time.time() + 61
    monkeypatch.setattr(cache.time, "time", lambda: later)
    assert cache.get("k") is None
    assert cache.prune() == 1


def test_nothing_is_kept_without_a_keep_time(cache):
    cache.put("k", "basketnews", {"a": 1}, keep=0)
    assert cache.get("k") is None


def test_clear_by_source(cache):
    cache.put("a", "basketnews", 1, keep=60)
    cache.put("b", "advanced-stats", 2, keep=60)
    assert cache.clear("basketnews") == 1
    assert cache.get("a") is None and cache.get("b") == 2
    assert cache.clear() == 1


def test_disabled_cache_reads_and_writes_nothing(cache, monkeypatch):
    cache.put("k", "basketnews", 1, keep=60)
    monkeypatch.setattr(cache, "DISABLED", True)
    assert cache.get("k") is None
    cache.put("j", "basketnews", 2, keep=60)
    monkeypatch.setattr(cache, "DISABLED", False)
    assert cache.get("j") is None


@pytest.mark.parametrize("rnd,kept", [(0, True), (2, True), (3, False), (4, False), (5, False), (6, True), (37, True)])
def test_keep_policy(ft, rnd, kept):
    meta = {"currentRound": 4}
    assert (ft.keep_for(meta, rnd) > 0) is kept  # the previous, current and next round are live


def test_gql_uses_a_kept_answer_without_asking_again(ft, cache, monkeypatch):
    calls = []
    monkeypatch.setattr(ft, "fetch", lambda *a, **k: calls.append(1) or {"data": {"n": len(calls)}})
    assert ft.gql("query { settled }", {"r": 1}, keep=3600) == {"n": 1}
    ft._cache.clear()  # a new run: memory is empty
    assert ft.gql("query { settled }", {"r": 1}, keep=3600) == {"n": 1}
    assert len(calls) == 1 and cache.STATS["hits"] == 1
    ft._cache.clear()
    assert ft.gql("query { live }", {"r": 5}) == {"n": 2}  # without keep: always asked
    ft._cache.clear()
    assert ft.gql("query { live }", {"r": 5}) == {"n": 3}


def test_a_kept_round_list_takes_season_fields_from_today(ft, monkeypatch):
    def view(pid, avg, health, rpts):
        return {"id": pid, "avgPts": avg, "gamesPlayed": 3, "season": {"pts": avg}, "health": health,
                "roundPts": rpts, "roundLine": None, "club": None, "games": [], "bnId": None}
    old_round = {"p1": view("p1", 10.0, "ready", 25.0)}
    today = {"p1": view("p1", 14.0, "out", None)}
    meta = {"currentRound": 5, "latestRound": 5, "firstRound": 0, "bnLeagueId": None, "seasonYear": None,
            "leagueId": "L", "pointCalcSystem": "modern"}

    monkeypatch.setattr(ft, "player_records", lambda meta_, stats_round, games_round, ttl, keep=0:
                        old_round if stats_round == 1 else today)
    monkeypatch.setattr(ft, "views_of", lambda data: {k: dict(v) for k, v in data.items()})
    p = ft.players(meta, 1, 1)["p1"]
    assert p["roundPts"] == 25.0                                   # the round's own numbers stay
    assert (p["avgPts"], p["health"], p["season"]["pts"]) == (14.0, "out", 14.0)  # season ones are today's


def test_player_views_are_built_once_and_copied(ft, monkeypatch):
    meta = {"currentRound": 1, "latestRound": 1, "firstRound": 0, "bnLeagueId": None, "seasonYear": None,
            "leagueId": "L2", "pointCalcSystem": "modern"}
    answer = {"p1": {"id": "p1", "avgPts": 5.0, "gamesPlayed": 1, "season": None, "health": None, "roundPts": 1.0,
                     "roundLine": None, "club": None, "games": [], "bnId": None}}
    built = []
    monkeypatch.setattr(ft, "player_records", lambda meta_, s, g, ttl, keep=0: answer)
    monkeypatch.setattr(ft, "views_of", lambda data: built.append(1) or {k: dict(v) for k, v in data.items()})
    first = ft.players(meta, 1, 1)
    first["p1"]["avgPts"] = 99  # a caller changing its copy
    second = ft.players(meta, 1, 1)
    assert second["p1"]["avgPts"] == 5.0 and len(built) == 1  # not rebuilt, and not changed by the first caller
    assert ft.players(meta, 1, 1, shared=True) is ft.players(meta, 1, 1, shared=True)
    answer = {"p1": dict(answer["p1"], avgPts=6.0)}  # a new download
    assert ft.players(meta, 1, 1)["p1"]["avgPts"] == 6.0 and len(built) == 2


def test_only_unknown_or_stale_players_need_a_wikidata_lookup(ft, clock):
    """Every such lookup is rationed per build (export.proballers_for): weekly re-checks of players
    with no Proballers page made mid-season builds take minutes when they were not."""
    from backend import proballers
    clock.set("2026-12-11T12:00:00+02:00")
    (ft.data_dir / "proballers.json").write_text(json.dumps({
        "a": {"name": "A", "url": "https://www.proballers.com/basketball/player/1/a", "checked": "2026-10-01"},
        "b": {"name": "B", "url": None, "checked": "2026-12-08"},
        "c": {"name": "C", "url": None, "checked": "2026-11-01"},
    }))
    need = {k: proballers.needs_lookup({"bnId": k, "id": k}) for k in ("a", "b", "c", "d")}
    assert need == {"a": False, "b": False, "c": True, "d": True}
