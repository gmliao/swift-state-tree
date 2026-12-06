# Generates the overload part of P13 (#1097 rev 3.1): the chain spelling.
import sys
SITE = 'fileID: String = #fileID, line: Int = #line'
out = []
def w(s=''): out.append(s)

def rs(k):  # resolver generics, prepare return, outputs type, where clause, names expr, outputs decode
    gens = ', '.join(f'R{i}: Resolver' for i in range(1, k+1))
    if k == 1:
        ret, outs = 'R1?', 'R1.Output?'
        names = 'names(v)'
        dec = 'o["R1"] as? R1.Output'
    else:
        ret = '(' + ', '.join(f'R{i}?' for i in range(1, k+1)) + ')'
        outs = '(' + ', '.join(f'R{i}.Output?' for i in range(1, k+1)) + ')'
        names = ' + '.join(f'names(v.{i-1})' for i in range(1, k+1))
        dec = '(' + ', '.join(f'o["R{i}"] as? R{i}.Output' for i in range(1, k+1)) + ')'
    where = ', '.join(f'R{i}.Dependencies == Services' for i in range(1, k+1))
    return gens, ret, outs, where, names, dec

def input_entry(name, chain, proto, inp, resp, node, maxk):
    # name: HandleAction; chain: ActionChain; proto: ActionPayload; inp: A; resp: 'A.Response' or 'Void'
    w(f'// MARK: - {name}')
    w(f'struct {chain}<{inp}: {proto}> {{ let site: String }}')
    w(f'/// The chain\'s start: `{name}(X.self)`, then the method named after the first stage.')
    w(f'func {name}<{inp}: {proto}>(_ type: {inp}.Type, {SITE}) -> {chain}<{inp}> {{ {chain}(site: "\\(fileID):\\(line)") }}')
    w(f'/// The apply-only shorthand: today\'s single-closure form.')
    w(f'func {name}<State: StateNodeProtocol, {inp}: {proto}>(_ type: {inp}.Type, {SITE}, _ body: @escaping @Sendable (inout State, {inp}, LandContext) -> {resp}) -> {node}<State> {{')
    w(f'    {node}(entry: TypedEntry<State, {inp}, Void, Void, {resp}>(prepareStage: nil, decode: {{ _ in () }}, validate: {{ _, _, _, _ in .accept }}, apply: {{ s, i, _, _, c in body(&s, i, c) }}))')
    w('}')
    w(f'extension {chain} {{')
    w(f'    func validate<State: StateNodeProtocol, Plan>(_ validate: @escaping @Sendable (State, {inp}, ValidateContext) -> Verdict<Plan>, apply: @escaping @Sendable (inout State, {inp}, Plan, LandContext) -> {resp}) -> {node}<State> {{')
    w(f'        {node}(entry: TypedEntry<State, {inp}, Void, Plan, {resp}>(prepareStage: nil, decode: {{ _ in () }}, validate: {{ s, i, _, c in validate(s, i, c) }}, apply: {{ s, i, _, p, c in apply(&s, i, p, c) }}))')
    w('    }')
    w(f'    func validate<State: StateNodeProtocol>(_ validate: @escaping @Sendable (State, {inp}, ValidateContext) -> Verdict<Void>, apply: @escaping @Sendable (inout State, {inp}, LandContext) -> {resp}) -> {node}<State> {{')
    w(f'        {node}(entry: TypedEntry<State, {inp}, Void, Void, {resp}>(prepareStage: nil, decode: {{ _ in () }}, validate: {{ s, i, _, c in validate(s, i, c) }}, apply: {{ s, i, _, _, c in apply(&s, i, c) }}))')
    w('    }')
    for k in range(1, maxk+1):
        gens, ret, outs, where, names, dec = rs(k)
        R = f'ResolvingNode<{node}<State>, Services>'
        pre = f'prepareStage: {{ s, i, c in let v = prepare(s, i, c); return {names} }}, decode: {{ o in {dec} }}'
        w(f'    func prepare<State: StateNodeProtocol, Services, {gens}>(_ prepare: @escaping @Sendable (State, {inp}, ValidateContext) -> {ret}, apply: @escaping @Sendable (inout State, {inp}, {outs}, LandContext) -> {resp}) -> {R} where {where} {{')
        w(f'        ResolvingNode(node: {node}(entry: TypedEntry<State, {inp}, {outs}, Void, {resp}>({pre}, validate: {{ _, _, _, _ in .accept }}, apply: {{ s, i, o, _, c in apply(&s, i, o, c) }})))')
        w('    }')
        w(f'    func prepare<State: StateNodeProtocol, Services, {gens}, Plan>(_ prepare: @escaping @Sendable (State, {inp}, ValidateContext) -> {ret}, validate: @escaping @Sendable (State, {inp}, {outs}, ValidateContext) -> Verdict<Plan>, apply: @escaping @Sendable (inout State, {inp}, {outs}, Plan, LandContext) -> {resp}) -> {R} where {where} {{')
        w(f'        ResolvingNode(node: {node}(entry: TypedEntry<State, {inp}, {outs}, Plan, {resp}>({pre}, validate: {{ s, i, o, c in validate(s, i, o, c) }}, apply: {{ s, i, o, p, c in apply(&s, i, o, p, c) }})))')
        w('    }')
        w(f'    func prepare<State: StateNodeProtocol, Services, {gens}>(_ prepare: @escaping @Sendable (State, {inp}, ValidateContext) -> {ret}, validate: @escaping @Sendable (State, {inp}, {outs}, ValidateContext) -> Verdict<Void>, apply: @escaping @Sendable (inout State, {inp}, {outs}, LandContext) -> {resp}) -> {R} where {where} {{')
        w(f'        ResolvingNode(node: {node}(entry: TypedEntry<State, {inp}, {outs}, Void, {resp}>({pre}, validate: {{ s, i, o, c in validate(s, i, o, c) }}, apply: {{ s, i, o, _, c in apply(&s, i, o, c) }})))')
        w('    }')
    w('}')
    w()

def lifecycle(name, chain, ret, wrap, maxk, with_validate):
    # ret(State) node type; wrap(expr) builds the node from an entry expression
    w(f'// MARK: - {name}')
    w(f'struct {chain} {{ let site: String }}')
    w(f'func {name}({SITE}) -> {chain} {{ {chain}(site: "\\(fileID):\\(line)") }}')
    w(f'func {name}<State: StateNodeProtocol>({SITE}, _ body: @escaping @Sendable (inout State, LandContext) -> Void) -> {ret} {{')
    w(f'    {wrap("TypedEntry<State, NoInput, Void, Void, Void>(prepareStage: nil, decode: { _ in () }, validate: { _, _, _, _ in .accept }, apply: { s, _, _, _, c in body(&s, c) })")}')
    w('}')
    w(f'extension {chain} {{')
    if with_validate:
        w(f'    func validate<State: StateNodeProtocol, Plan>(_ validate: @escaping @Sendable (State, ValidateContext) -> Verdict<Plan>, apply: @escaping @Sendable (inout State, Plan, LandContext) -> Void) -> {ret} {{')
        w(f'        {wrap("TypedEntry<State, NoInput, Void, Plan, Void>(prepareStage: nil, decode: { _ in () }, validate: { s, _, _, c in validate(s, c) }, apply: { s, _, _, p, c in apply(&s, p, c) })")}')
        w('    }')
        w(f'    func validate<State: StateNodeProtocol>(_ validate: @escaping @Sendable (State, ValidateContext) -> Verdict<Void>, apply: @escaping @Sendable (inout State, LandContext) -> Void) -> {ret} {{')
        w(f'        {wrap("TypedEntry<State, NoInput, Void, Void, Void>(prepareStage: nil, decode: { _ in () }, validate: { s, _, _, c in validate(s, c) }, apply: { s, _, _, _, c in apply(&s, c) })")}')
        w('    }')
    for k in range(1, maxk+1):
        gens, rt, outs, where, names, dec = rs(k)
        R = f'ResolvingNode<{ret}, Services>'
        pre = f'prepareStage: {{ s, _, c in let v = prepare(s, c); return {names} }}, decode: {{ o in {dec} }}'
        w(f'    func prepare<State: StateNodeProtocol, Services, {gens}>(_ prepare: @escaping @Sendable (State, ValidateContext) -> {rt}, apply: @escaping @Sendable (inout State, {outs}, LandContext) -> Void) -> {R} where {where} {{')
        w(f'        ResolvingNode(node: {wrap(f"TypedEntry<State, NoInput, {outs}, Void, Void>({pre}, validate: {{ _, _, _, _ in .accept }}, apply: {{ s, _, o, _, c in apply(&s, o, c) }})", inner=True)})')
        w('    }')
        if with_validate:
            w(f'    func prepare<State: StateNodeProtocol, Services, {gens}, Plan>(_ prepare: @escaping @Sendable (State, ValidateContext) -> {rt}, validate: @escaping @Sendable (State, {outs}, ValidateContext) -> Verdict<Plan>, apply: @escaping @Sendable (inout State, {outs}, Plan, LandContext) -> Void) -> {R} where {where} {{')
            w(f'        ResolvingNode(node: {wrap(f"TypedEntry<State, NoInput, {outs}, Plan, Void>({pre}, validate: {{ s, _, o, c in validate(s, o, c) }}, apply: {{ s, _, o, p, c in apply(&s, o, p, c) }})", inner=True)})')
            w('    }')
            w(f'    func prepare<State: StateNodeProtocol, Services, {gens}>(_ prepare: @escaping @Sendable (State, ValidateContext) -> {rt}, validate: @escaping @Sendable (State, {outs}, ValidateContext) -> Verdict<Void>, apply: @escaping @Sendable (inout State, {outs}, LandContext) -> Void) -> {R} where {where} {{')
            w(f'        ResolvingNode(node: {wrap(f"TypedEntry<State, NoInput, {outs}, Void, Void>({pre}, validate: {{ s, _, o, c in validate(s, o, c) }}, apply: {{ s, _, o, _, c in apply(&s, o, c) }})", inner=True)})')
            w('    }')
    w('}')
    w()

input_entry('HandleAction', 'ActionChain', 'ActionPayload', 'A', 'A.Response', 'AnyActionHandler', 2)
input_entry('HandleEvent', 'EventChain', 'ClientEventPayload', 'E', 'Void', 'AnyClientEventHandler', 0)
input_entry('HandleServerInput', 'ServerInputChain', 'ServerInputPayload', 'I', 'Void', 'AnyServerInputHandler', 0)
def directive(e, inner=False):
    return f'directive({e})' if inner else f'return directive({e})'
def node(n):
    return lambda e, inner=False: (f'{n}(entry: {e})' if inner else f'return {n}(entry: {e})')
lifecycle('OnInitialize', 'InitializeChain', 'LifetimeDirective<State>', directive, 3, True)
lifecycle('OnFinalize', 'FinalizeChain', 'LifetimeDirective<State>', directive, 3, False)
lifecycle('OnJoin', 'OnJoinChain', 'OnJoinNode<State>', node('OnJoinNode'), 3, False)
lifecycle('OnLeave', 'OnLeaveChain', 'OnLeaveNode<State>', node('OnLeaveNode'), 3, False)

# CanJoin: validate-only; its validate keeps the scoped LandContext (rev 3.1 MF-3).
w('// MARK: - CanJoin: validate only; validate takes the scoped LandContext, as today (rev 3.1 MF-3)')
w('struct CanJoinChain { let site: String }')
w(f'func CanJoin({SITE}) -> CanJoinChain {{ CanJoinChain(site: "\\(fileID):\\(line)") }}')
w(f'func CanJoin<State: StateNodeProtocol>({SITE}, _ validate: @escaping @Sendable (State, PlayerSession, LandContext) -> JoinDecision) -> CanJoinNode<State> {{')
w('    CanJoinNode(entry: TypedJoinEntry<State, Void>(prepareStage: nil, decode: { _ in () }, validate: { s, p, _, c in validate(s, p, c) }))')
w('}')
w('extension CanJoinChain {')
for k in range(1, 4):
    gens, rt, outs, where, names, dec = rs(k)
    w(f'    func prepare<State: StateNodeProtocol, Services, {gens}>(_ prepare: @escaping @Sendable (State, PlayerSession, ValidateContext) -> {rt}, validate: @escaping @Sendable (State, PlayerSession, {outs}, LandContext) -> JoinDecision) -> ResolvingNode<CanJoinNode<State>, Services> where {where} {{')
    w(f'        ResolvingNode(node: CanJoinNode(entry: TypedJoinEntry<State, {outs}>(prepareStage: {{ s, p, c in let v = prepare(s, p, c); return {names} }}, decode: {{ o in {dec} }}, validate: {{ s, p, o, c in validate(s, p, o, c) }})))')
    w('    }')
w('}')
sys.stdout.write('\n'.join(out) + '\n')
