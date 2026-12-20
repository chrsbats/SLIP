from collections import UserDict

import pytest
from etcher import DB, RD

from slip import ScriptRunner
from slip import slip_core as core
from slip.slip_library import get_sig, sig


@pytest.mark.parametrize('gateway', ['host-object', 'host-data', 'as-slip'])
@pytest.mark.parametrize('marked', [False, True])
def test_gateways_retain_native_graph_identity(gateway, marked):
    child = {'hp': 10}
    if marked:
        child['__slip__'] = {'type': 'scope', 'prototype': 'Person'}
    raw = {'child': child, 'items': [child]}
    raw['self'] = raw
    received = []
    with ScriptRunner(host_data=lambda key: raw,
                      background_io=False) as runner:
        runner.root_scope['raw'] = raw
        runner.root_scope['receive'] = received.append
        source = 'as-slip raw' if gateway == 'as-slip' \
            else gateway + " 'root'"
        result = runner.handle_script(
            'data: ' + source + '; receive data; data',
        )
        assert result.status == 'ok', result.error_message
        assert result.value is raw and received[0] is raw
        assert result.value['child'] is result.value['items'][0] is child
        assert result.value['self'] is raw


@pytest.mark.parametrize('container', [dict, UserDict])
def test_runtime_metadata_drives_nested_scope_behavior(container):
    parent = container(meta={'parent': None}, kind='parent', hp=100)
    prototype = container(meta={'parent': parent}, kind='player')
    child = container(meta={'parent': prototype}, hp=10)
    graph = {'items': [child], 'ordinary': {'meta': {'headers': {}}}}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['Player'] = prototype
        runner.root_scope['graph'] = graph
        result = runner.handle_script('''
            describe: fn {value: Player} ['player']
            describe: fn {value} ['other']
            scoped: fn {value: `scope`} [true]
            data: graph.items[0]
            with data [hp: hp + 1]
            #[describe data, scoped data, is-a data Player,
              type-of data = `scope`, data.kind,
              data.meta.parent = Player, data.hp,
              type-of graph.ordinary = `dict`, sort (keys data)]
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == ['player', True, True, True, 'player', True,
                                11, True, ['hp']]
        assert runner.scope['data'] is child and child['hp'] == 11
        assert parent['hp'] == 100
        description = get_sig(runner.scope['describe'].methods[0])
        assert sig(description).parameters[0].annotation is prototype


@pytest.mark.parametrize('marker', ['meta', '__slip__'])
def test_nested_persistent_scopes_dispatch_and_link_without_conversion(
    tmp_path, monkeypatch, marker,
):
    from etcher import RD, RL

    def snapshot(value):
        raise AssertionError('Implicit persistent snapshot')

    monkeypatch.setattr(RD, '__call__', snapshot)
    monkeypatch.setattr(RL, '__call__', snapshot)
    db = DB(str(tmp_path / 'native.db'))
    try:
        if marker == 'meta':
            db['Parent'] = {'meta': {'parent': None}, 'kind': 'parent'}
            db['Player'] = {'meta': {'parent': db['Parent']}, 'kind': 'player'}
            metadata = {'parent': db['Player']}
        else:
            metadata = {'type': 'scope', 'prototype': 'Player'}
        db['child'] = {marker: metadata, 'hp': 10}
        db['root'] = {'nested': {'items': [db['child']]}, 'target': {},
                      'links': [None], 'tags': ['a']}
        root, child = db['root'], db['child']
        with ScriptRunner(host_data=lambda key: root,
                          background_io=False) as runner:
            if marker == 'meta':
                runner.root_scope['Player'] = db['Player']
            else:
                setup = runner.handle_script("Player: scope #{kind: 'player'}")
                assert setup.status == 'ok', setup.error_message
            result = runner.handle_script('''
                describe: fn {value: Player} [value.kind]
                root: host-object 'root'
                saved: root.nested.items[0]
                root.target.child: saved
                root.links[0]: saved
                root.target.tags: root.tags
                root.target.fresh: #{child: saved, values: #[1, 2]}
                saved.hp: 20
                #[describe saved, is-a saved Player,
                  type-of saved = `scope`, root.tags + #['b']]
            ''')
            assert result.status == 'ok', result.error_message
            assert result.value == ['player', True, True, ['a', 'b']]
            assert runner.scope['root'] is root
            assert isinstance(runner.scope['saved'], RD)
            assert root['target']['child'].uid == child.uid
            assert root['links'][0].uid == child.uid
            assert root['target']['fresh']['child'].uid == child.uid
            assert root['target']['tags'].uid == root['tags'].uid
            assert child['hp'] == root['links'][0]['hp'] == 20
            assert list(root['target']['fresh']['values']) == [1, 2]
            root['nested']['items'][0] = {marker: metadata, 'hp': 30}
            changed = runner.handle_script('''
                saved.hp: 21
                #[saved.hp, root.nested.items[0].hp]
            ''')
            assert changed.status == 'ok', changed.error_message
            assert changed.value == [21, 30]
            assert child['hp'] == 21
            returned = runner.handle_script('saved')
            assert returned.status == 'ok', returned.error_message
            db['returned'] = returned.value
            assert db['returned'].uid == child.uid
    finally:
        db.shutdown()


def test_dict_marker_lookup_is_lazy_and_follows_live_precedence():
    reads = []

    class Key(str):
        __hash__ = str.__hash__

        def __eq__(self, other):
            reads.append(str(self))
            return super().__eq__(other)

    runtime = {'parent': None}
    stored = {'type': 'scope'}
    box = {Key('meta'): runtime, Key('__slip__'): stored}
    assert core.scope_metadata(box) is runtime
    assert reads == ['meta']
    reads.clear()
    runtime.clear()
    assert core.scope_metadata(box) is stored
    assert reads == ['meta', '__slip__']
    del box['meta']
    reads.clear()
    assert core.scope_metadata(box) is stored
    assert reads == ['__slip__']
    stored['type'] = 'bad'
    with pytest.raises(ValueError, match='Unsupported __slip__ type'):
        core.scope_metadata(box)
    box.clear()
    assert core.scope_metadata(box) is None


def test_marker_lookup_honors_custom_containment_before_get():
    class Hidden(dict):
        def __contains__(self, key):
            return key != 'meta' and super().__contains__(key)

        def get(self, key, *args):
            assert key != 'meta'
            return super().get(key, *args)

    stored = {'type': 'scope'}
    box = Hidden(meta={'parent': None}, __slip__=stored)
    assert core.scope_metadata(box) is stored


def test_member_reflection_tracks_custom_equality_during_marker_lookup():
    class Key(str):
        reflect = False
        __hash__ = str.__hash__

        def __eq__(self, other):
            if other == 'meta':
                return self.reflect
            return super().__eq__(other)

    class Changing(dict):
        def get(self, name, *args):
            if name == '__slip__':
                key.reflect = not key.reflect
            return super().get(name, *args)

    key = Key('hp')
    marker = {'type': 'scope'}
    box = Changing(__slip__=marker, hp=7)
    scope = core.Scope()
    # The marker is retrieved between deciding whether to wrap it and
    # deciding whether the host key still asks for metadata.
    assert core.member_value(box, key, scope=scope) is marker
    assert core.member_value(box, key, scope=scope) == 7


def test_inherited_read_respects_live_prototypes_and_lookup_overrides():
    calls = []

    class Parent(core.Scope):
        def lookup(self, key):
            calls.append(key)
            return super().lookup(key) + 1

    child = {'__slip__': {'type': 'scope', 'prototype': 'Base'}}
    frame = core.Scope({'Base': Parent({'hp': 7})},
                       parent={'meta': {'parent': child}})
    reflected = core.member_value(child, 'meta', scope=frame)
    assert reflected['parent'] is frame['Base']
    assert frame.lookup('hp') == 8
    frame['Base'] = core.Scope({'hp': 10})
    assert frame.lookup('hp') == 10
    assert calls == ['hp']
    assert reflected['parent'] is frame['Base']
    with pytest.raises(KeyError):
        core.member_value(child, '__slip__', scope=frame)


def test_native_scope_schema_and_parent_lookup():
    with ScriptRunner(background_io=False) as runner:
        result = runner.handle_script('''
            Parent: #{meta: #{parent: none}, kind: 'parent'}
            Child: #{meta: #{parent: Parent}, own: 7}
            data: #{meta: #{parent: Child}}
            Shape: #{meta: #{parent: Schema}, hp: `int`}
            #[data.kind, data/../own, data.meta.parent = Child,
              validate #{hp: 10} Shape]
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == ['parent', 7, True, {'hp': 10}]


def test_public_command_uses_native_scope_prototype(tmp_path):
    source = tmp_path / 'commands.slip'
    source.write_text('''
        Person: #{meta: #{parent: none}, kind: 'person'}
        describe: fn {value: Person} [value.kind]
        greet-method: fn {person: Person} [describe person.friend]
        greet: command greet-method |public
    ''')
    friend = {'__slip__': {'type': 'scope', 'prototype': 'Person'}}
    raw = {'__slip__': {'type': 'scope', 'prototype': 'Person'},
           'friend': friend}
    with ScriptRunner(host_data=lambda key: raw,
                      background_io=False) as runner:
        commands = runner.import_public_module('file://' + str(source))
        command = {'function': 'greet', 'arguments': {'person': 'id:p'}}
        result = commands.run_json_command(command)
        assert result.status == 'ok', result.error_message
        assert result.value == 'person'


def test_stored_metadata_writes_and_saved_metadata_keep_their_objects():
    metadata = {'type': 'scope', 'prototype': 'Person'}
    raw = {'__slip__': metadata, 'hp': 10}
    with ScriptRunner(host_data=lambda key: raw,
                      background_io=False) as runner:
        result = runner.handle_script('''
            Person: scope #{kind: 'person'}
            Monster: scope #{kind: 'monster'}
            data: host-object 'item'
            saved-meta: data.meta
            data.meta.parent: Monster
            data.kind
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == 'monster'
        assert metadata['prototype'] == 'Monster'
        result = runner.handle_script('''
            data.__slip__: #{type: 'scope', prototype: 'Person'}
            #[saved-meta.parent = Monster, data.meta.parent = Person]
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == [True, True]


@pytest.mark.parametrize('persistent_annotation', [False, True])
def test_scope_metadata_identity_survives_native_ingestion(
    tmp_path, persistent_annotation,
):
    prototype = {'meta': {'parent': None, 'type-id': 'player'},
                 'kind': 'player'}
    db = DB(str(tmp_path / 'identity.db'))
    try:
        db['child'] = {'meta': {'parent': prototype}}
        db['Player'] = prototype
        with ScriptRunner(background_io=False) as runner:
            runner.root_scope['Player'] = db['Player'] \
                if persistent_annotation else prototype
            runner.root_scope['child'] = db['child']
            result = runner.handle_script('''
                describe: fn {value: Player} [value.kind]
                #[describe child, is-a child Player]
            ''')
            assert result.status == 'ok', result.error_message
            assert result.value == ['player', True]
    finally:
        db.shutdown()


@pytest.mark.parametrize('expression', [
    'with data [hp: hp + 1]; data.hp',
    "has data 'hp'", 'data.hp: + 1; data.hp',
])
def test_named_prototype_lookup_retains_lexical_context(expression):
    data = {'__slip__': {'type': 'scope', 'prototype': 'Person'}}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['data'] = data
        setup = runner.handle_script('Person: scope #{hp: 10}')
        assert setup.status == 'ok', setup.error_message
        result = runner.handle_script(expression)
        assert result.status == 'ok', result.error_message
        assert result.value == (True if expression.startswith('has') else 11)
        assert runner.scope['Person']['hp'] == 10


@pytest.mark.parametrize('expression', [
    "has data 'hp'", 'data.hp: + 1; data.hp',
])
def test_constructed_scope_with_named_parent_keeps_context(expression):
    with ScriptRunner(background_io=False) as runner:
        result = runner.handle_script('''
            Person: scope #{hp: 10}
            Stored: #{'__slip__': #{type: 'scope', prototype: 'Person'}}
            data: create Stored
        ''' + expression)
        assert result.status == 'ok', result.error_message
        assert result.value == (True if expression.startswith('has') else 11)


@pytest.mark.parametrize('expression', [
    'inherit data Person', 'data.meta.parent: Person',
])
def test_runtime_scopes_persist_as_native_data(tmp_path, expression):
    db = DB(str(tmp_path / 'parents.db'))
    try:
        db['data'] = {'meta': {'parent': None}}
        with ScriptRunner(background_io=False) as runner:
            runner.root_scope['data'] = db['data']
            result = runner.handle_script('''
                Person: scope #{hp: 10}
            ''' + expression + '; #[is-a data Person, data.hp]')
            assert result.status == 'ok', result.error_message
            assert result.value == [True, 10]
            assert isinstance(db['data']['meta']['parent'], RD)
            assert db['data']['meta']['parent']['hp'] == 10
            created = runner.handle_script('create Person [hp: 20]')
            assert created.status == 'ok', created.error_message
            assert type(created.value) is dict
            db['created'] = created.value
            runner.root_scope['stored'] = db['created']
            result = runner.handle_script('is-a stored Person')
            assert result.status == 'ok', result.error_message
            assert result.value is True
    finally:
        db.shutdown()


def test_validation_reads_inherited_native_scope_fields():
    with ScriptRunner(background_io=False) as runner:
        result = runner.handle_script('''
            Parent: #{meta: #{parent: none}, hp: 10}
            data: #{meta: #{parent: Parent}}
            validate data (schema #{hp: `int`})
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == {'hp': 10}


def test_body_reflection_distinguishes_equal_but_distinct_prototypes():
    with ScriptRunner(background_io=False) as runner:
        result = runner.handle_script('''
            A: #{meta: #{parent: none}}
            B: #{meta: #{parent: none}}
            describe: fn {x: A} ['a']
            describe: fn {x: B} ['b']
            get-body describe {x: B}
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == [['b']]


def test_scope_construction_and_field_collections_use_native_mappings():
    data = {'hp': 10}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['raw'] = data
        result = runner.handle_script('''
            obj: scope raw
            #[len obj, core-len obj, keys obj, sort obj,
              map (fn {key} [key]) obj]
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == [1, 1, ['hp'], ['hp'], ['hp']]
        assert runner.scope['obj'] is data
        assert type(data) is dict and data['meta']['parent'] is None


@pytest.mark.parametrize('metadata', [
    {'meta': {'parent': None}}, {'__slip__': {'type': 'scope'}},
])
def test_scope_key_operations_do_not_fetch_field_values(metadata):
    class Fields(dict):
        def __getitem__(self, key):
            if key not in ('meta', '__slip__'):
                raise AssertionError('Key operation fetched a field value')
            return super().__getitem__(key)

    data = Fields(metadata, hp=10)
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['data'] = data
        result = runner.handle_script('''
            #[keys data, len data, has data 'hp',
              map (fn {key} [key]) data]
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == [['hp'], 1, True, ['hp']]


def test_native_scope_errors_use_the_slip_type_name():
    with ScriptRunner(background_io=False) as runner:
        result = runner.handle_script('''
            A: scope #{}
            B: scope #{}
            describe: fn {value: A} ['a']
            describe (create B)
        ''')
        assert result.status == 'err'
        assert 'args: (scope)' in result.error_message


def test_prototype_lookup_probes_each_dictionary_once_and_stays_live():
    probes = []

    class Name(str):
        def __hash__(self):
            probes.append(str(self))
            return super().__hash__()

    name = Name('Person')
    child = {'__slip__': {'type': 'scope', 'prototype': name}}
    first, second = core.Scope(), core.Scope()
    root = core.Scope({'Person': first})
    frame = core.Scope(parent=root)
    assert core.scope_parent(child, frame) is first
    assert probes == ['Person', 'Person']
    probes.clear()
    frame['Person'] = second
    assert core.scope_parent(child, frame) is second
    assert probes == ['Person']
    frame['Person'] = None
    with pytest.raises(TypeError, match='Expected scope prototype'):
        core.scope_parent(child, frame)
    frame.meta['lexical'] = root
    assert core.scope_parent(child, frame) is first
    root['Person'] = second
    assert core.scope_parent(child, frame) is second


def test_custom_bindings_control_visibility_and_can_change_the_overlay():
    events = []

    class Bindings(dict):
        visible = False

        def __contains__(self, name):
            events.append('contains')
            return self.visible

        def __getitem__(self, name):
            events.append('read')
            frame.meta['lexical'] = root
            return super().__getitem__(name)

        def get(self, *args):
            raise AssertionError('bypassed containment')

    child = {'__slip__': {'type': 'scope', 'prototype': 'Person'}}
    outer, inner = core.Scope(), core.Scope()
    root = core.Scope({'Person': outer})
    frame = core.Scope(parent=root)
    frame.bindings = Bindings(Person=inner)
    assert core.scope_parent(child, frame) is outer
    assert events == ['contains']
    frame.bindings.visible = True
    assert core.scope_parent(child, frame) is inner
    assert events == ['contains', 'contains', 'read']
    del frame.meta['lexical']
    frame['Person'] = None
    assert core.scope_parent(child, frame) is outer


def test_configuration_fields_do_not_shadow_lexical_prototype_names():
    raw = {'__slip__': {'type': 'scope', 'prototype': 'Person'},
           'Person': 'a data field'}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['raw'] = raw
        result = runner.handle_script('''
            Person: scope #{hp: 10}
            with raw [hp: hp + 1]
            raw.hp
        ''')
        assert result.status == 'ok', result.error_message
        assert result.value == 11
        assert raw['Person'] == 'a data field'


@pytest.mark.parametrize('preferred', [None, 'Person'])
def test_stored_parent_reads_visible_names_once_per_assignment(preferred):
    class Bindings(dict):
        def __getitem__(self, name):
            reads.append(name)
            return super().__getitem__(name)

    person = core.make_scope()
    person['meta']['name'] = preferred
    alias = core.make_scope()
    alias['meta']['type-id'] = person['meta']['type-id']
    outer = core.Scope()
    outer.bindings = Bindings(Person=person, Other=alias)
    inner = core.Scope(parent=outer)
    inner.bindings = Bindings(Person=core.make_scope())
    marker = {'type': 'scope'}
    value = {'__slip__': marker}

    reads = []
    core.set_scope_parent(value, person, inner)
    assert reads == ['Person', 'Other']
    assert marker['prototype'] == 'Other'
    assert core.scope_parent(value, inner) is alias

    del outer['Other']
    with pytest.raises(ValueError, match='bound name'):
        core.set_scope_parent(value, person, inner)
    assert marker['prototype'] == 'Other'

    inner['Person'] = alias
    core.set_scope_parent(value, person, inner)
    assert marker['prototype'] == 'Person'
    assert core.scope_parent(value, inner) is alias


def test_stored_parent_prefers_its_name_and_skips_overlay_data_fields():
    person = core.make_scope()
    root = core.Scope({'Alias': person, 'Person': person})
    frame = core.Scope(parent=root)
    frame.meta['lexical'] = root
    frame.bindings = {'Person': 'data', 'Alias': 'data'}
    value = {'__slip__': {'type': 'scope'}}
    person['meta']['name'] = 'Person'
    core.set_scope_parent(value, person, frame)
    assert value['__slip__']['prototype'] == 'Person'
    person['meta']['name'] = None
    core.set_scope_parent(value, person, frame)
    assert value['__slip__']['prototype'] == 'Alias'
    assert core.scope_parent(value, frame) is person


def test_serialized_parent_requires_a_bound_prototype_before_writing():
    raw = {'__slip__': {'type': 'scope', 'prototype': 'Person'}}
    with ScriptRunner(background_io=False) as runner:
        runner.root_scope['raw'] = raw
        result = runner.handle_script('''
            Person: scope #{}
            raw.meta.parent: (scope #{hp: 10})
        ''')
        assert result.status == 'err'
        assert 'bound name' in result.error_message
        assert raw['__slip__']['prototype'] == 'Person'


def test_scope_constructs_on_a_persistent_mapping_in_place(tmp_path):
    db = DB(str(tmp_path / 'construct.db'))
    try:
        db['data'] = {'hp': 10}
        data = db['data']
        with ScriptRunner(background_io=False) as runner:
            runner.root_scope['raw'] = data
            result = runner.handle_script('data: scope raw; data')
            assert result.status == 'ok', result.error_message
            assert result.value is data
            assert isinstance(data['meta']['type-id'], int)
            invalid = runner.handle_script('inherit data 7')
            assert invalid.status == 'err'
            assert 'Scope parent' in invalid.error_message
            assert data['meta']['parent'] is None
    finally:
        db.shutdown()


def test_public_factory_command_retains_target_namespace_ancestry(tmp_path):
    source = tmp_path / 'factory.slip'
    source.write_text('''
        Person: scope #{kind: 'person'}
        make: fn {} [fn {person: Person} [person.kind]]
        greet-method: make
        greet: command greet-method |public
    ''')
    raw = {'__slip__': {'type': 'scope', 'prototype': 'Person'}}
    with ScriptRunner(host_data=lambda key: raw,
                      background_io=False) as runner:
        runner.root_scope['Person'] = 7
        commands = runner.import_public_module('file://' + str(source))
        result = commands.run_json_command({
            'function': 'greet', 'arguments': {'person': 'id:p'},
        })
        assert result.status == 'ok', result.error_message
        assert result.value == 'person'
        assert runner.root_scope['Person'] == 7
