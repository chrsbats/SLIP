"""Architectural acceptance of direct paths and bound operations."""

import gc
import weakref
from collections import UserDict
from unittest.mock import patch

import pytest

from slip import slip_core as core
from slip.slip_library import library_scope
from slip.slip_syntax import parse


def test_prepared_scalar_writes_never_select_destinations():
    scope = core.language_scope()
    code = core.bind(parse('i: 5; i: i + 1; i: + 4'), scope, {'i'})
    with patch.object(core.Write, '__call__', side_effect=AssertionError), \
            patch.object(core, 'expand_one', side_effect=AssertionError), \
            patch.object(core, 'finish_many', side_effect=AssertionError):
        assert core.execute(code, scope) == scope['i'] == 10


@pytest.mark.parametrize('factory', [core.Scope, dict, UserDict])
def test_member_store_classifies_receiver_once_for_naming_and_overloads(
    factory,
):
    box = factory()
    data = core.make_scope()
    scope = core.language_scope()
    scope.update(box=box, data=data)
    code = core.bind(parse('''
        box.slot: data
        box.self: box
        box.pick: fn {x} [x]
        box.pick: fn {x: int} [x + 1]
    '''), scope)
    with patch.object(core, 'isinstance', create=True,
                      wraps=isinstance) as check:
        core.execute(code, scope)
    assert sum(obj is box and kind is core.Scope
               for (obj, kind), _ in check.call_args_list) == 4
    assert box['slot'] is data
    assert box['self'] is box
    assert data['meta']['name'] == ('slot' if factory is core.Scope else None)
    assert core.invoke(box['pick'], [5], scope) == 6
    assert core.invoke(box['pick'], ['a'], scope) == 'a'


def test_bound_names_use_the_known_frame_for_mapping_and_update_writes():
    scope = core.language_scope()
    scope.update(data=core.make_scope(), other=core.make_scope(), i=3)
    code = core.bind(parse('slot: data; [item]: #[other]; i: + 4'), scope)
    with patch.object(core, 'isinstance', create=True,
                      wraps=isinstance) as check:
        assert core.execute(code, scope) == 7
    assert not any(obj is scope and kind is core.Scope
                   for (obj, kind), _ in check.call_args_list)
    assert scope['slot']['meta']['name'] == 'slot'
    assert scope['item']['meta']['name'] == 'item'


def test_native_member_store_reuses_strings_and_normalizes_computed_paths():
    class Frame(core.Scope):
        pass

    scope = core.language_scope()
    keys = iter(['second', core.PathLiteral(core.Path(['third'])), 4])
    scope.update(box=Frame(), field=lambda: next(keys))
    code = core.bind(parse('box.(field): data'), scope)
    direct = core.bind(parse('box.first: data'), scope)
    for name in ('first', 'second', 'third', 4):
        data = core.make_scope()
        scope['data'] = data
        with (
            patch.object(core, 'scope_key', wraps=core.scope_key) as convert,
            patch.object(core, 'isinstance', create=True,
                         wraps=isinstance) as check,
        ):
            result = core.execute(direct if name == 'first' else code, scope)
        assert result is scope['box'].bindings[name] is data
        if name in ('first', 'second'):
            convert.assert_not_called()
            checks = sum(kind is str and type(obj) is str and obj == name
                         for (obj, kind), _ in check.call_args_list)
            assert checks == (0 if name == 'first' else 1)
            assert data['meta']['name'] == name
        else:
            assert data['meta']['name'] is None


def test_member_store_honors_overridden_setter_after_receiver_replacement():
    writes = []

    class Redirect(core.Scope):
        def __setitem__(self, key, value):
            writes.append((key, value))
            super().__setitem__(core.PathLiteral(core.Path(['actual'])), value)

    scope = core.language_scope()
    scope.update(box=core.Scope(), data=core.make_scope())
    code = core.bind(parse('box.slot: data'), scope)
    core.execute(code, scope)
    target = scope['box'] = Redirect()
    data = scope['data'] = core.make_scope()
    assert core.execute(code, scope) is data
    assert writes == [('slot', data)]
    assert target.bindings == {'actual': data}
    assert data['meta']['name'] == 'slot'


@pytest.mark.parametrize('operation', [core.local_keys, core.iterate,
                                       core.length])
def test_scope_enumeration_classifies_once_and_tracks_local_keys(operation):
    parent = core.Scope({'inherited': 0})
    for value in (core.Scope(parent=parent), {'meta': {'parent': parent}},
                  {'__slip__': {'type': 'scope'}}):
        value['first'] = 1
        with patch.object(core, 'isinstance', create=True,
                          wraps=isinstance) as check:
            result = operation(value)
            if operation is not core.length:
                result = list(result)
        assert result == (1 if operation is core.length else ['first'])
        assert sum(x is value and kind is core.Scope
                   for (x, kind), _ in check.call_args_list) == 1
        value['second'] = 2
        if operation is core.length:
            assert operation(value) == 2
        else:
            assert list(operation(value)) == ['first', 'second']


@pytest.mark.parametrize('named', [False, True])
@pytest.mark.parametrize('factory', [core.make_scope, core.Scope])
def test_parent_receiver_is_classified_once_per_lookup(named, factory):
    parent = factory({'value': 5})
    scope = core.Scope({'Base': parent}, parent='Base' if named else parent)

    def check_once(operation):
        with patch.object(core, 'isinstance', create=True,
                          wraps=isinstance) as check:
            result = operation()
        assert sum(value is parent and kind is core.Scope
                   for (value, kind), _ in check.call_args_list) == 1
        return result

    assert check_once(lambda: 'value' in scope)
    parent['value'] = 7
    assert check_once(lambda: scope.lookup('value')) == 7
    del parent['value']
    assert not check_once(lambda: 'value' in scope)
    assert check_once(lambda: scope.get('value')) is None


@pytest.mark.parametrize('assignment', [
    'op: 7; box.op: 8; .op: 9',
    '[op, box.op, .op]: #[7, 8, 9]',
])
def test_later_assignment_shadows_a_callable_only_at_its_own_location(
    assignment,
):
    scope = core.language_scope()
    scope['op'] = lambda: 42
    code = core.bind(parse(f'''
        i: 0
        while [i < 2] [
            previous: op
            {assignment}
            i: + 1
        ]
        #[previous, op, box.op, .op]
    '''), scope)
    frame = core.Scope(parent=scope)
    frame['box'] = {}
    frame['.'] = {}
    assert core.execute(code, frame) == [7, 7, 8, 9]
    assert scope['op']() == 42


@pytest.mark.parametrize('base', [dict, list])
def test_callable_container_is_data_even_before_a_pipe(base):
    class Snapshot(base):
        def __call__(self):
            raise AssertionError('materialized a live container')

    scope = core.language_scope()
    scope['keep'] = lambda value: value
    data = Snapshot()
    for terms in ([data], [data, core.Path(['keep'], mode='pipe')]):
        with patch.object(core, 'callable', create=True,
                          wraps=callable) as check:
            prepared = core.convert(terms, scope)
        assert sum(call.args[0] is data for call in check.call_args_list) == 1
        assert core.evaluate(prepared[::-1], scope) is data


def test_pluck_classifies_each_live_receiver_once():
    scope = core.language_scope()
    code = core.bind(parse('teams.players.hp'), scope, {'teams'})
    players = [{'hp': 1}, {'hp': 2}]
    single = {'hp': 3}
    teams = scope['teams'] = [{'players': players}, {'players': single}]
    with patch.object(core, 'is_list', wraps=core.is_list) as check:
        assert core.execute(code, scope) == [1, 2, 3]
    assert [call.args[0] for call in check.call_args_list] == [
        teams, players, single,
    ]
    scope['teams'] = {'players': single}
    assert core.execute(code, scope) == 3


@pytest.mark.parametrize('path, computed', [
    ('teams.players.stats.hp', None),
    ('teams.players.(field).hp', 'stats'),
    ('teams.players.stats.(field)', 'hp'),
])
def test_prepared_pluck_reuses_field_names_through_reads_and_stores(
    path, computed,
):
    scope = core.language_scope()
    scope['field'] = lambda: computed
    read, write, update, broadcast = [
        core.bind(parse(path + suffix), scope, {'teams', 'data'})
        for suffix in ('', ': #[7, 8, 9]', ': + 1', ': data')
    ]
    stats = [{'hp': 1}, core.Scope({'hp': 2}), {'hp': 3}]
    players = [{'stats': item} for item in stats]
    scope['teams'] = [{'players': players[:2]}, {'players': players[2]}]
    data = scope['data'] = core.make_scope()
    with (
        patch.object(core, 'isinstance', create=True,
                     wraps=isinstance) as test,
        patch.object(core, 'type', create=True, wraps=type) as kind,
    ):
        assert core.execute(read, scope) == [1, 2, 3]
        assert core.execute(write, scope) == [7, 8, 9]
        assert core.execute(update, scope) == [8, 9, 10]
        core.execute(broadcast, scope)
    keys = [call.args[0] for call in test.call_args_list + kind.call_args_list]
    checked = [k for k in keys if type(k) is str and
               k in ('players', 'stats', 'hp')]
    assert checked == ([computed] * 4 if computed else [])
    assert all(item['hp'] is data for item in stats)
    assert data['meta']['name'] == 'hp'
    scope['teams'] = [{'players': {'stats': {'hp': 42}}}]
    assert core.execute(read, scope) == [42]


def test_computed_pluck_preserves_original_keys_for_overridden_setters():
    writes = []

    class Redirect(core.Scope):
        def __setitem__(self, key, value):
            writes.append((key, value))
            super().__setitem__('actual', value)

    scope = core.language_scope()
    path = core.PathLiteral(core.Path(['mp']))
    keys = iter(['hp', path, 4])
    plain, custom = core.Scope(), Redirect()
    scope.update(rows=[{'stats': plain}, {'stats': custom}],
                 field=lambda: next(keys))
    code = core.bind(parse('rows.stats.(field): data'), scope)
    for key, name in [('hp', 'hp'), (path, 'mp'), (4, 4)]:
        data = scope['data'] = core.make_scope()
        assert core.execute(code, scope) == [data, data]
        assert writes.pop() == (key, data)
        assert plain.bindings[name] is custom.bindings['actual'] is data
        assert data['meta']['name'] == ('hp' if name == 'hp' else None)
    assert not writes


@pytest.mark.parametrize('key', ['hp', '(field)'])
def test_filtered_pluck_preserves_field_and_index_destinations(key):
    scope = core.language_scope()
    rows = [core.Scope({'hp': 1}), core.Scope({'hp': [1, 10]})]
    a, b = core.Scope(), core.Scope()
    fields = iter(['hp'])
    scope.update(rows=rows, field=lambda: next(fields), a=a, b=b)
    code = core.bind(parse(f'rows.{key}[< 3]: #[a, b]'), scope)
    assert core.execute(code, scope) == [a, b]
    assert rows[0]['hp'] is a
    assert rows[1]['hp'] == [b, 10]
    assert a.meta['name'] == 'hp'
    assert 'name' not in b.meta


def test_mixed_pluck_reads_computed_field_once_per_execution():
    scope = core.language_scope()
    names = iter(['stats', 'bonus'])
    scope['field'] = lambda: next(names)
    players = [{'stats': {'hp': n}, 'bonus': {'hp': 0}} for n in (1, 2)]
    scope['teams'] = [{'players': players}]
    code = core.bind(parse('teams.players.(field).hp: + 3'), scope)
    assert core.execute(code, scope) == [4, 5]
    assert core.execute(code, scope) == [3, 3]
    assert [p['stats']['hp'] for p in players] == [4, 5]
    assert [p['bonus']['hp'] for p in players] == [3, 3]


def test_chained_receiver_reads_once_and_rejects_writes_before_reading():
    scope = core.language_scope()
    reads = []

    def first(scope):
        reads.append('first')
        return second

    def current(scope):
        reads.append('second')
        return scope['current']

    outer, second = core.Get(first), core.Get(current)
    scope.update(entry={}, target={'ref': outer})
    code = core.bind(parse('entry.name: target.ref.name'), scope,
                     {'entry', 'target'})
    for name in ('Jo', 'Pat'):
        scope['current'] = {'name': name}
        with patch.object(core, 'isinstance', create=True,
                          wraps=isinstance) as check:
            assert core.execute(code, scope) == name
        probes = [
            value for (value, kind), _ in check.call_args_list
            if kind is core.Get and (value is outer or value is second)
        ]
        assert probes == [outer, second]
        assert scope['entry'] == {'name': name}
        assert reads == ['first', 'second']
        reads.clear()

    for source in ("target.ref.name: 'new'", 'target.ref.name: + 1',
                   '~target.ref.name'):
        with pytest.raises(PermissionError, match='read-only'):
            core.execute(core.bind(parse(source), scope), scope)
    assert reads == []
    assert scope['current'] == {'name': 'Pat'}


def test_prepared_fields_follow_replaced_receivers():
    class Host:
        name = 'host'

    scope = core.language_scope()
    source = parse('entry.name: target.name')
    code = core.bind(source, scope, {'entry', 'target'})
    for target, expected in [
        ({'name': 'plain'}, 'plain'),
        ([{'name': 'a'}, {'name': 'b'}], ['a', 'b']),
        (Host(), 'host'),
    ]:
        scope['entry'], scope['target'] = {}, target
        assert core.execute(code, scope) == expected
        assert scope['entry'] == {'name': expected}
    scope['entry'] = [{}, {}]
    assert core.execute(code, scope) == ['host', 'host']
    assert scope['entry'] == [{'name': 'host'}, {'name': 'host'}]


def test_live_method_keeps_neither_bound_methods_nor_old_receivers():
    class Host:
        factor = 2

        def scale(self, value):
            return self.factor * value

    scope = core.language_scope()
    scope['host'] = Host()
    old = weakref.ref(scope['host'])
    code = core.bind(parse('host.scale 4'), scope, {'host'})
    assert core.execute(code, scope) == 8
    size = len(scope.signatures)
    for _ in range(1000):
        assert core.execute(code, scope) == 8
    assert len(scope.signatures) == size
    assert core.invoke(Host.scale, [scope['host'], 5], scope) == 10
    scope['host'] = Host()
    scope['host'].factor = 3
    gc.collect()
    assert old() is None
    assert core.execute(code, scope) == 12

    def replacement(self, value, *, scope):
        return value + scope['delta']

    scope['delta'] = 1
    Host.scale = replacement
    assert core.execute(code, scope) == 5


def test_builtin_method_lookup_does_not_keep_the_container_alive():
    class Items(list):
        pass

    class Host:
        @property
        def count(self):
            return self.items.count

    scope = core.language_scope()
    host = scope['host'] = Host()
    host.items = Items([3, 3])
    old = weakref.ref(host.items)
    code = core.bind(parse('host.count 3'), scope, {'host'})
    assert core.execute(code, scope) == 2
    host.items = Items([])
    gc.collect()
    assert old() is None
    assert core.execute(code, scope) == 0


def test_ordinary_nested_paths_do_not_enter_selection():
    scope = core.language_scope()
    scope["obj"] = {"child": {"hp": 10}}
    with patch.object(core, "expand_one", side_effect=AssertionError("expand")), \
            patch.object(core, "finish_many", side_effect=AssertionError("select")):
        assert core.execute(parse("obj.child.hp"), scope) == 10
        assert core.execute(parse("obj.child.hp: 20"), scope) == 20
        assert core.execute(parse("obj.child.hp: + 2"), scope) == 22
        assert core.execute(parse("~obj.child.hp"), scope) == 22
        scope["field"] = "hp"
        assert core.execute(parse("obj.child.(field): 10"), scope) == 10
        assert core.execute(parse("obj.child.(field)"), scope) == 10
        assert core.execute(parse("~obj.child.(field)"), scope) == 10
        scope["index"], scope["rows"] = 0, [{"hp": 10}]
        assert core.execute(parse("rows[index].hp"), scope) == 10
        assert core.execute(parse("rows[index].hp: 20"), scope) == 20
        assert core.execute(parse("~rows[index].hp"), scope) == 20
    assert scope["obj"]["child"] == {}


@pytest.mark.parametrize(('expression', 'bounds', 'expected'), [
    ('rows[(probe 1):(probe 3)]: #[7]', [1, 3], [{'n': 0}, 7]),
    ('rows[(probe 1):(probe 3)].n: + 4', [1, 3],
     [{'n': 0}, {'n': 5}, {'n': 6}]),
])
def test_slice_write_reuses_bound_slice_and_preserves_targets(
    expression, bounds, expected,
):
    scope = core.language_scope()
    calls = []
    rows = [{'n': n} for n in range(3)]
    scope.update(rows=rows, probe=lambda n: calls.append(n) or n)
    code = core.bind(parse(expression), scope)
    with patch.object(core, 'isinstance', create=True,
                      wraps=isinstance) as check:
        core.execute(code, scope)
    assert calls == bounds
    assert rows == expected
    assert not any(isinstance(call.args[0], core.Slice)
                   for call in check.call_args_list)


@pytest.mark.parametrize('suffix', [
    '[.hp < limit]', '[index]', '.(index)', '[:(end)]',
])
@pytest.mark.parametrize('prefix', ['rows', 'teams.rows'])
def test_selection_reuses_keys_and_reads_live_operands(prefix, suffix):
    scope = core.language_scope()
    rows = [{'hp': 2}, {'hp': 8}]
    scope.update(rows=rows, teams=[{'rows': rows}], limit=5, index=0, end=1)
    source = parse(prefix + suffix + '.hp')[0][0]
    path = core.convert_path(source, scope, {'limit', 'index', 'end'})
    prepared = path.keys[-2]
    with (
        patch.object(core, 'isinstance', create=True,
                     wraps=isinstance) as test,
        patch.object(core, 'type', create=True, wraps=type) as kind,
    ):
        read = core.path_access(path)
        first = read(scope)
        scope.update(limit=10, index=1, end=2)
        second = read(scope)
    assert all(call.args[0] is not prepared
               for call in test.call_args_list + kind.call_args_list)
    if suffix in ('[index]', '.(index)'):
        assert (first, second) == ((2, 8) if prefix == 'rows' else ([2], [8]))
    else:
        assert (first, second) == ([2], [2, 8])


@pytest.mark.parametrize('first', [
    7, core.PathLiteral(core.Path(['rows'])), core.Navigation.CURRENT,
])
def test_initial_scope_key_does_not_classify_later_keys(first):
    scope = core.Scope()
    rows = [{'hp': 1}, {'hp': 2}]
    scope.update({7: rows, 'rows': rows, 'field': 'hp'})
    keys = [first]
    if first is core.Navigation.CURRENT:
        keys.append('rows')
    keys.append(core.Get(lambda frame: frame['field']))
    path = core.convert_path(core.Path(keys), scope, None)
    read = core.path_access(path)
    put = core.setter(path)
    assert read(scope) == [1, 2]
    assert put(3, scope) == [3, 3]
    assert rows == [{'hp': 3}, {'hp': 3}]
    scope['field'] = 1
    assert read(scope) is rows[1]
    assert put(9, scope) == 9
    assert rows == [{'hp': 3}, 9]


def test_bound_destinations_follow_the_invocation_frame():
    scope = core.language_scope()
    assign = core.bind(parse('[hp, .hp, /hp]: #[1, 2, 3]'), scope)
    deletes = [core.bind(parse(expr), scope)
               for expr in ('~hp', '~.hp', '~/hp')]
    for _ in range(2):
        root = core.Scope()
        frame = core.Scope({'.': {}}, parent=root)
        assert core.execute(assign, frame) == [1, 2, 3]
        assert frame.bindings == {'hp': 1, '.': {'hp': 2}}
        assert root.bindings == {'hp': 3}
        assert [core.execute(code, frame) for code in deletes] == [1, 2, 3]
        assert frame.bindings == {'.': {}}
        assert root.bindings == {}


@pytest.mark.parametrize('source', ['/: 5', '~/'])
def test_empty_root_destination_fails_at_execution(source):
    scope = core.language_scope()
    code = core.bind(parse(source), scope)
    with pytest.raises(KeyError, match='Empty write path'):
        core.execute(code, scope)


def test_direct_delete_binds_without_selection_and_runs_options_afterward():
    scope = core.language_scope()
    events = []
    scope.update(hp=3, note=lambda: events.append('hp' in scope))
    source = parse('~hp#(note: note)')
    with patch.object(core, 'walk', side_effect=AssertionError):
        code = core.bind(source, scope)
        assert core.execute(code, scope) == 3
        with pytest.raises(KeyError):
            core.execute(code, scope)
    assert events == [False]


@pytest.mark.parametrize('expr', [
    '~box.hp', '~box.(field)', '~rows.hp', '~rows.(field)',
])
def test_native_delete_uses_prepared_names_and_invalidates_only_overlays(expr):
    class Frame(core.Scope):
        pass

    scope = core.language_scope()
    rows = [Frame({'hp': 1}), core.Scope({'hp': 2})]
    rows[0].meta['lexical'] = scope
    field = iter(['hp'])
    scope.update(box=rows[0], rows=rows, field=lambda: next(field))
    code = core.bind(parse(expr), scope)
    with (
        patch.object(core, 'scope_key', wraps=core.scope_key) as normalize,
        patch.object(core, 'metadata_changed',
                     wraps=core.metadata_changed) as changed,
    ):
        assert core.execute(code, scope) == 1
    normalize.assert_not_called()
    changed.assert_called_once_with(rows[0].bindings, 'hp')
    assert rows[0].bindings == {}
    assert rows[1].bindings == ({} if 'rows' in expr else {'hp': 2})


def test_vector_delete_honors_each_accessor_in_reverse_order():
    events = []

    class Read(core.Scope):
        def __getitem__(self, key):
            events.append(('get', self, key))
            return super().__getitem__(key) + 10

    class Drop(core.Scope):
        def __delitem__(self, key):
            events.append(('del', self, key))
            super().__delitem__(key)

    class Both(Read, Drop):
        pass

    scope = core.language_scope()
    code = core.bind(parse('~rows[:].(field)'), scope)
    for key, name in [('hp', 'hp'), (7, 7),
                      (core.PathLiteral(core.Path(['hp'])), 'hp')]:
        a, b, c = Read({name: 1}), Drop({name: 2}), Both({name: 3})
        scope.update(rows=[a, b, c], field=lambda: key)
        assert core.execute(code, scope) == 11
        assert events == [('get', c, key), ('del', c, key),
                          ('del', b, key), ('get', a, key)]
        assert all(not row.bindings for row in (a, b, c))
        events.clear()


def test_slice_delete_retains_index_and_computed_key_kinds():
    scope = core.language_scope()
    keys = iter([7, core.PathLiteral(core.Path(['hp']))])
    scope.update(rows=[core.Scope({7: 1, 'hp': 2}),
                       core.Scope({7: 3, 'hp': 4})], field=lambda: next(keys))
    code = core.bind(parse('~rows[:].(field)'), scope)
    with patch.object(core, 'scope_key', side_effect=AssertionError):
        assert core.execute(code, scope) == 1
        assert core.execute(code, scope) == 2
    assert all(not row.bindings for row in scope['rows'])


def test_vector_update_shares_the_literal_but_reads_its_current_name():
    class Key(core.PathLiteral):
        pass

    key = Key(core.Path(['a']))
    calls = []

    class Redirect(core.Scope):
        def __setitem__(self, original, value):
            calls.append(original)
            super().__setitem__(original, value)
            original.path.keys[0] = 'b'

    scope = core.language_scope()
    rows = [Redirect({'a': 1}), core.Scope({'a': 2, 'b': 7})]
    scope.update(rows=rows, field=lambda: key)
    code = core.bind(parse('rows[:].(field): + 1'), scope)
    with patch.object(core, 'isinstance', create=True,
                      wraps=isinstance) as check:
        assert core.execute(code, scope) == [2, 8]
    assert calls[0] is key
    assert rows[1].bindings == {'a': 2, 'b': 8}
    # The override delegates to public indexing, which accepts arbitrary keys.
    assert sum(obj is key and kind is core.PathLiteral
               for (obj, kind), _ in check.call_args_list) == 2


def test_delete_follows_a_path_literal_edited_during_lookup():
    key = core.PathLiteral(core.Path(['a']))

    class Change(core.Scope):
        def lookup(self, name):
            key.path.keys[0] = 'b'
            return super().lookup(name)

    scope = core.language_scope()
    box = scope['box'] = Change({'a': 1, 'b': 2})
    scope['field'] = lambda: key
    assert core.execute(parse('~box.(field)'), scope) == 1
    assert box.bindings == {'a': 1}


def test_pluck_navigation_keeps_literal_and_computed_keys_distinct():
    scope = core.language_scope()
    nav = core.Navigation
    rows = [
        core.Scope({'hp': n, nav.CURRENT: {'hp': n + 10},
                    nav.IDENTITY: {'hp': n + 20}, nav.PARENT: {'hp': n + 30}},
                   parent=core.Scope({'hp': n + 100}))
        for n in (1, 2)
    ]
    choices = iter([nav.CURRENT, nav.IDENTITY, nav.PARENT, nav.PARENT])
    scope.update(teams=[{'row': r} for r in rows], row=rows[0],
                 choice=lambda: next(choices))
    update = core.bind(parse('teams.row/../hp: + 1'), scope)
    read = core.bind(parse('teams.row.(choice).hp'), scope)
    assert core.execute(update, scope) == [102, 103]
    rows[0].parent = core.Scope({'hp': 50})
    assert core.execute(update, scope) == [51, 104]
    assert core.execute(parse('teams.row::hp'), scope) == [1, 2]
    assert core.execute(read, scope) == [11, 12]
    assert core.execute(read, scope) == [21, 22]
    assert core.execute(read, scope) == [51, 104]
    assert core.execute(parse('row.(choice).hp'), scope) == 31


@pytest.mark.parametrize('prefix', ['rows', 'teams.rows'])
def test_computed_selection_can_change_from_query_to_slice(prefix):
    class Filter(core.Query):
        pass

    class Bounds(core.Slice):
        pass

    scope = core.language_scope()
    rows = [{'hp': 1}, {'hp': 10}]
    teams = [{'rows': rows}, {'rows': [{'hp': 2}, {'hp': 20}]}]
    bounds = []
    keys = iter([Filter(parse('.hp < 5'), True),
                 Bounds(parse('start'), parse('end'))])
    scope.update(rows=rows, teams=teams, key=lambda: next(keys),
                 start=lambda: bounds.append(1) or 1,
                 end=lambda: bounds.append(2) or 2)
    code = core.bind(parse(prefix + '[key].hp: + 1'), scope)
    count = 1 if prefix == 'rows' else 2
    assert core.execute(code, scope) == [2, 3][:count]
    assert bounds == []
    assert core.execute(code, scope) == [11, 21][:count]
    assert bounds == [1, 2] * count
    assert rows == [{'hp': 2}, {'hp': 11}]


def test_computed_key_can_change_from_index_to_native_slice():
    scope = core.language_scope()
    scope.update(rows=[{'hp': 2}, {'hp': 8}, {'hp': 9}], key=1)
    code = core.bind(parse('rows[key].hp: + 1'), scope)
    assert core.execute(code, scope) == 9
    scope['key'] = slice(None, None, 2)
    assert core.execute(code, scope) == [3, 10]
    assert scope['rows'] == [{'hp': 3}, {'hp': 9}, {'hp': 10}]


def test_slice_after_pluck_evaluates_live_bounds_per_receiver():
    scope = core.language_scope()
    rows = [{'vals': [1]}, {'vals': [2]}]
    calls = []

    def end():
        values = rows[len(calls)]['vals']
        calls.append(values[0])
        values.append(0)
        return len(values)

    scope.update(rows=rows, end=end)
    code = core.bind(parse('rows.vals[1:(end)]: #[7, 8]'), scope)
    assert core.execute(code, scope) == [7, 8]
    assert calls == [1, 2]
    assert rows == [{'vals': [1, 7]}, {'vals': [2, 8]}]


@pytest.mark.parametrize(('expression', 'expected', 'remaining'), [
    ('objects[key]', [1], {'hp': 1, 'mana': 9}),
    ('objects[key]: 77', [77], {'hp': 77, 'mana': 9}),
    ('objects[key]: + 2', [3], {'hp': 3, 'mana': 9}),
    ('~objects[key]', 1, {'mana': 9}),
])
def test_computed_pluck_evaluates_key_once(expression, expected, remaining):
    scope = core.language_scope()
    calls = []

    def key():
        calls.append('key')
        return 'hp' if len(calls) == 1 else 'mana'

    scope['key'] = key
    scope['objects'] = [{'hp': 1, 'mana': 9}]
    core.execute(parse(f'probe: fn {{}} [{expression}]'), scope)
    assert core.invoke(scope['probe'], [], scope) == expected
    assert calls == ['key']
    assert scope['objects'] == [remaining]


def test_query_extension_does_not_reread_its_host_prefix():
    scope = core.language_scope()
    reads = []
    players = [{"hp": 10}, {"hp": 90}]

    class Host:
        def __getitem__(self, key):
            reads.append(key)
            return players

    scope["obj"] = Host()
    assert core.execute(parse("obj.players[.hp < 50].hp"), scope) == [10]
    assert reads == ["players"]
    reads.clear()
    result = core.execute(parse("obj.players[.hp < 50].hp: + 5"), scope)
    assert result == [15]
    assert reads == ["players"]
    assert players == [{"hp": 15}, {"hp": 90}]


def test_scalar_filter_keeps_the_already_read_value():
    scope = core.language_scope()
    reads = []

    class Host:
        def __getitem__(self, key):
            reads.append(key)
            return 10

    scope["obj"] = Host()
    assert core.execute(parse("obj.hp[< 50]"), scope) == [10]
    assert reads == ["hp"]


def test_scalar_filter_after_a_computed_key_keeps_its_original_target():
    scope = core.language_scope()
    scope["rows"], scope["index"] = [10, 90], 0
    assert core.execute(parse("rows[index][< 50]"), scope) == [10]
    result = core.execute(parse("rows[index][< 50]: + 5"), scope)
    assert result == [15]
    assert scope["rows"] == [15, 90]


@pytest.mark.parametrize(("source", "expected"), [
    ("#[1, 2 + 3]", [1, 5]), ("#{answer: 2 + 3}", {"answer": 5}),
    ('"answer {{2 + 3}}"', "answer 5"), ("(2 + 3)", 5),
])
def test_syntax_descriptors_become_getters(source, expected):
    scope = core.language_scope()
    symbolic = parse(source)
    saved = core.convert(symbolic[0], scope)
    assert isinstance(saved[0], core.Get)
    assert saved[0] is not symbolic[0][0]
    assert core.evaluate(list(reversed(saved)), scope) == expected


def test_grouped_function_results_stay_values_when_used_as_arguments():
    scope = core.language_scope()

    def identity(value):
        return value

    scope["identity"] = identity
    function = core.execute(parse("identity (fn {} [7])"), scope)
    assert isinstance(function, core.Lambda)
    assert function(scope=scope) == 7


def test_native_calls_need_no_runtime_signature_interpretation():
    scope = core.Scope(parent=library_scope())
    calls = []

    def contextual(value, *, scope):
        calls.append((value, scope))
        return value + 1

    scope["contextual"] = contextual
    saved = core.convert(parse("contextual 10")[0], scope)
    assert saved[0] is core.scope_arguments
    assert saved[1] is contextual
    with patch.object(core.inspect, "signature",
                      side_effect=AssertionError("sig")):
        assert core.evaluate(list(reversed(saved)), scope) == 11
        assert core.evaluate(list(reversed(saved)), scope) == 11
    assert calls == [(10, scope), (10, scope)]


def test_dynamic_assignment_stores_evaluated_function_data():
    scope = core.language_scope()
    calls = []

    def value():
        calls.append("called")
        return 7

    scope["values"] = [value]
    result = core.execute(parse("call 'saved:' values"), scope)
    assert result is value
    assert scope["saved"] is value
    assert calls == []
