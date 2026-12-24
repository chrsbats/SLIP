from unittest.mock import patch

import pytest
from etcher import DB, DBConnections, RD

from slip import ScriptRunner
from slip import slip_persistence


@pytest.fixture
def db(tmp_path):
    store = DB(str(tmp_path / 'scene.db'))
    try:
        yield store
    finally:
        store.shutdown()


def run(runner, source):
    result = runner.handle_script(source)
    assert result.status == 'ok', result.error_message
    return result.value


def test_host_namespace_persists_data_and_shared_scope_links(tmp_path):
    path = str(tmp_path / 'world.db')
    store = DB(path)
    try:
        store['world'] = {'player': {'hp': 40}, 'marker': {'description': 'player'}}
        with ScriptRunner(background_io=False) as runner:
            runner.root_scope['world'] = store['world']
            assert run(runner, '''
                world.player.meta: world.marker
                world.alias: world.player
                world.alias.hp: + 10
                #[world.player.hp, type-of world.player = `dict`]
            ''') == [50, True]
            with patch.object(RD, 'backrefs', property(
                lambda self: pytest.fail('a marker edit walked its users')
            )):
                assert run(runner, '''
                    world.marker.type-id: 42
                    type-of world.alias = `scope`
                ''')
    finally:
        store.shutdown()

    reopened = DB(path, redis=DBConnections().connect(path))
    try:
        world = reopened['world']
        assert world['player'].uid == world['alias'].uid
        with ScriptRunner(background_io=False) as runner:
            runner.root_scope['world'] = world
            assert run(runner, '''
                #[world.player.hp, world.alias.meta.type-id, type-of world.player = `scope`]
            ''') == [50, 42, True]
    finally:
        reopened.shutdown()


@pytest.mark.parametrize('metadata', [
    {}, {'meta': {'parent': None}}, {'__slip__': {'type': 'scope'}},
])
def test_warm_membership_and_reads_only_touch_application_fields(db, metadata):
    db['target'] = dict(metadata, hp=10)
    source = "#['hp' in target, target.hp]"
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['target'] = db['target']
        assert run(runner, source) == [True, 10]
        target = db['target']
        target['hp'] = 42
        runner.root_scope['target'] = target
        pipe = target.db.pipe
        with patch.object(slip_persistence, 'metadata_field',
                          side_effect=AssertionError('reselected marker')), \
                patch.object(pipe, 'hget', wraps=pipe.hget) as reads, \
                patch.object(pipe, 'hexists', wraps=pipe.hexists) as checks:
            assert run(runner, source) == [True, 42]
            checks.assert_called_once_with(target.uid, 'hp')
            reads.assert_called_once_with(target.uid, 'hp')


def test_resolver_lexical_edit_invalidates_the_host_namespace(db):
    db['player'] = {'__slip__': {'type': 'scope', 'prototype': 'Person'}}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['player'] = db['player']
        runner.root_scope['marker'] = db['player']['__slip__']
        assert run(runner, '''
            Person: scope #{hp: 10}
            Monster: scope #{hp: 20}
            Bank: resolver #{}
            change: fn {this: Bank} [marker.prototype: 'Monster']
            player.hp
        ''') == 10
        assert run(runner, 'Bank |change; player.hp') == 20


def test_shared_marker_writes_dispatch_and_persist(tmp_path):
    path = str(tmp_path / 'shared.db')
    store = DB(path)
    try:
        store['marker'] = {'type': 'scope', 'prototype': 'Person'}
        for key in ('a', 'b'):
            store[key] = {'__slip__': store['marker']}
        with ScriptRunner(background_io=False) as runner:
            for key in ('a', 'b', 'marker'):
                runner.root_scope[key] = store[key]
            assert run(runner, '''
                Person: scope #{kind: 'person'}
                Monster: scope #{kind: 'monster'}
                describe: fn {x: Person} [1]
                describe: fn {x: Monster} [2]
                saved: a.meta
                #[a.kind, describe b]
            ''') == ['person', 1]
            assert run(runner, '''
                saved.parent: Monster
                #[a.kind, b.kind, describe b]
            ''') == ['monster', 'monster', 2]
            assert store['marker']['prototype'] == 'Monster'
            assert run(runner, '''
                marker.prototype: 'Person'
                #[saved.parent = Person, b.kind, describe a]
            ''') == [True, 'person', 1]
            assert run(runner, '''
                update marker #{prototype: 'Monster'}
                a.__slip__: #{type: 'scope', prototype: 'Person'}
                #[saved.parent = Monster, a.kind, b.kind]
            ''') == [True, 'person', 'monster']
    finally:
        store.shutdown()
    # Older Etcher releases retain closed connections in the default pool.
    reopened = DB(path, redis=DBConnections().connect(path))
    try:
        assert reopened['a']['__slip__']['prototype'] == 'Person'
        assert reopened['b']['__slip__']['prototype'] == 'Monster'
    finally:
        reopened.shutdown()


def test_warm_prototype_uses_current_lexical_binding(db):
    db['data'] = {'__slip__': {'type': 'scope', 'prototype': 'Person'}}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['data'] = db['data']
        assert run(runner, '''
            Person: scope #{kind: 'global'}
            local: fn {} [Person: scope #{kind: 'local'}; data.kind]
            #[data.kind, local, data.kind]
        ''') == ['global', 'local', 'global']


def test_shared_marker_missing_type_id_uses_each_owners_default(db):
    db['marker'] = {'type': 'scope'}
    for key in ('a', 'b'):
        db[key] = {'__slip__': db['marker']}
    with ScriptRunner(background_io=False) as runner:
        for key in ('marker', 'a', 'b'):
            runner.root_scope[key] = db[key]
        ids = [db['a'].uid, db['b'].uid]
        source = '#[a.meta.type-id, b.meta.type-id]'
        assert run(runner, source) == ids
        pipe = db['marker'].db.pipe
        with patch.object(pipe, 'hget', side_effect=AssertionError):
            assert run(runner, source) == ids
        run(runner, 'marker.type-id: none')
        assert run(runner, source) == [None, None]
        run(runner, '~marker.type-id')
        assert run(runner, source) == ids


def test_reflected_marker_and_backing_mapping_share_invalidation(db):
    db['a'] = {'__slip__': {'type': 'scope'}}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['a'] = db['a']
        runner.root_scope['marker'] = db['a']['__slip__']
        source = '#[type-of a.meta = `scope`, type-of marker = `scope`]'
        assert run(runner, source) == [False, False]
        run(runner, 'marker.meta: #{type-id: 42}')
        assert run(runner, source) == [True, True]
        run(runner, '~a.meta.meta')
        assert run(runner, source) == [False, False]


def test_negative_validation_is_shared_until_the_marker_changes(db):
    db['marker'] = {'name': 'data'}
    for key in ('a', 'b'):
        db[key] = {'meta': db['marker']}
    with ScriptRunner(background_io=False) as runner:
        for key in ('marker', 'a', 'b'):
            runner.root_scope[key] = db[key]
        assert run(runner, 'type-of a = `dict`')
        with patch.object(slip_persistence, '_validate_marker',
                          side_effect=AssertionError('reclassified')):
            assert run(runner, 'type-of b = `dict`')
        run(runner, 'marker.type-id: 42')
        assert run(runner, 'type-of a = `scope`')
        assert run(runner, 'type-of b = `scope`')


def test_shared_marker_validation_is_reused_until_its_shape_changes(db):
    db['marker'] = {'type': 'scope'}
    for key in ('a', 'b'):
        db[key] = {'__slip__': db['marker'], 'hp': 5}
    with ScriptRunner(background_io=False) as runner:
        for key in ('marker', 'a', 'b'):
            runner.root_scope[key] = db[key]
        assert run(runner, 'a.hp') == 5
        with patch.object(slip_persistence, '_validate_marker',
                          side_effect=AssertionError('reclassified')):
            assert run(runner, "b.hp: 6; #['hp' in a, b.hp]") == [True, 6]
        run(runner, "marker.type: 'bad'")
        invalid = runner.handle_script('b.hp')
        assert 'Unsupported __slip__ type' in invalid.error_message
        run(runner, "marker.type: 'scope'")
        assert run(runner, 'b.hp') == 6
        run(runner, 'marker.version: 2')
        invalid = runner.handle_script('a.hp')
        assert 'Unsupported __slip__ version' in invalid.error_message
        run(runner, '~marker.version')
        assert run(runner, 'a.hp') == 5


def test_evicted_marker_still_invalidates_its_cached_users(db):
    db['marker'] = {'type': 'scope'}
    db['a'] = {'__slip__': db['marker'], 'hp': 7}
    db['other'] = {'hp': 8}
    with ScriptRunner(background_io=False) as runner:
        runner._metadata = slip_persistence.metadata_cache(limit=2)
        for key in ('marker', 'a', 'other'):
            runner.root_scope[key] = db[key]
        assert run(runner, '#[a.hp, a.hp, other.hp, a.hp]') == [7, 7, 8, 7]
        run(runner, "marker.type: 'bad'")
        assert 'Unsupported __slip__ type' in \
            runner.handle_script('a.hp').error_message


def test_shared_runtime_marker_gains_and_loses_scope_identity(db):
    db['data'] = {'meta': {'description': 'application data'}}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['data'] = db['data']
        runner.root_scope['marker'] = db['data']['meta']
        run(runner, """
            pick: fn {v: scope} ['scope']
            pick: fn {v: dict} ['dict']
            pick: fn {v} ['fallback']
        """)
        assert run(runner, 'type-of data = `dict`')
        assert run(runner, 'pick data') == 'dict'
        assert run(runner, 'marker.type-id: 42; type-of data = `scope`')
        assert run(runner, 'pick data') == 'scope'
        assert run(runner, '~marker.type-id; type-of data = `dict`')
        assert run(runner, 'pick data') == 'dict'


def test_store_identity_and_eviction(db, tmp_path):
    other = DB(str(tmp_path / 'other.db'))
    try:
        db['data'] = {'hp': 1}
        plain = db['data']
        marked = RD(other, uid=plain.uid)
        marked['__slip__'] = {'type': 'scope'}
        with ScriptRunner(background_io=False) as runner:
            runner._metadata = slip_persistence.metadata_cache(limit=2)
            runner.root_scope['a'] = plain
            runner.root_scope['b'] = marked
            assert run(runner, 'type-of a = `dict`')
            assert run(runner, 'type-of b = `scope`')
            pipe = plain.db.pipe
            with patch.object(pipe, 'hget', wraps=pipe.hget) as reads:
                assert run(runner, 'type-of a = `dict`')
                reads.assert_any_call(plain.uid, '__slip__')
            assert run(runner, 'scope a; type-of a = `scope`')
            assert run(runner, '~a.meta; type-of a = `dict`')
    finally:
        other.shutdown()
