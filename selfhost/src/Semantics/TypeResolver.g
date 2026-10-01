/*
 * TypeResolver.g - the main pass: untyped AST to typed IR, all type checking happens here
 *
 * Ports Appa/src/Semantics/TypeResolver.cs.
 *
 * Author: u/ApparentlyPlus
 */

import "selfhostlib/String.g";
import "selfhostlib/List.g";
import "selfhostlib/Map.g";
import "selfhostlib/Set.g";
import "selfhostlib/Optional.g";
import "selfhostlib/Char.g";
import "selfhostlib/Int.g";
import "selfhostlib/Long.g";
import "selfhostlib/Algorithms.g";
import "src/Diagnostics/TextSpan.g";
import "src/Diagnostics/Diagnostic.g";
import "src/Syntax/Ast.g";
import "src/IR/Ir.g";
import "src/Semantics/ScopeBinder.g";
import "src/Semantics/ScopeTree.g";
import "src/Semantics/SignatureKey.g";
import "src/Semantics/SymbolTable.g";
import "src/Semantics/Monomorphizer.g";
import "src/Lowering/IrWalker.g";
import "src/Backend/Mangler.g";

/*
 * The reading of an integer literal. C# hands back four values through three `out` parameters;
 * Gata says the same thing as one union, which also makes the failure case unmissable.
 */
union IntLit { Parsed(int64 value, String type, Optional[String] cText), Bad }

module Literals {

    /*
     * ParseInt - Reads an integer literal the way section 2.5 of the language spec describes:
     * decimal or hex, with u/U and l/L suffix characters in any run, and the inferred type read
     * off the suffixes and the magnitude.
     */
    public IntLit func ParseInt(String raw) {
        let int end = raw.Length();
        let bool hasU = false;
        let int lCount = 0;

        while (end > 0) {
            let char c = raw.CharAt(end - 1);
            if (c == 'u' || c == 'U') { hasU = true; }
            else if (c == 'l' || c == 'L') { lCount = lCount + 1; }
            else { break; }
            end = end - 1;
        }

        let bool hasSuffix = end < raw.Length();
        let String core = raw.Substring(0, end);
        let bool isHex = core.Length() > 2 && core.CharAt(0) == '0' && (core.CharAt(1) == 'x' || core.CharAt(1) == 'X');

        let uint64 mag = 0 as uint64;
        let bool ok = false;
        if (isHex) { ok = Literals.ParseHex(core.Substring(2, core.Length() - 2), ref mag); }
        else { ok = Literals.ParseDec(core, ref mag); }
        if (!ok) { return IntLit.Bad(); }

        let String type = Literals.IntLitType(mag, hasU, lCount >= 1);

        let Optional[String] cText = isHex || hasSuffix
            ? Optional.Some(raw) : (type == "uint64" ? Optional.Some(Int.ToUnsignedString(mag) + "ULL") : Optional[String].None());

        return IntLit.Parsed(Literals.Reinterpret(mag), type, cText);
    }

    /*
     * IntValue - The value of an integer literal, or fallback when it doesn't parse
     */
    public int64 func IntValue(String raw, int64 fallback) {
        match (Literals.ParseInt(raw)) {
            case Parsed(v, ty, ct) { return v; }
            case Bad { return fallback; }
        }
    }

    /*
     * IntLitType - The canonical Gata spelling an integer literal's magnitude and suffixes infer
     */
    private String func IntLitType(uint64 mag, bool hasU, bool isLong) {
        if (hasU && isLong) { return "uint64"; }
        if (isLong) { return "int64"; }
        if (hasU) { return mag <= 4294967295u ? "uint" : "uint64"; }
        if (mag <= 2147483647u) { return "int"; }
        if (mag <= 9223372036854775807u) { return "int64"; }
        return "uint64";
    }

    /*
     * Reinterpret - The bits of a uint64 read back as int64, C#'s `unchecked((long)mag)`
     */
    private int64 func Reinterpret(uint64 mag) {
        if (mag <= 9223372036854775807u) { return mag as int64; }
        return (mag - 9223372036854775808u) as int64 - 9223372036854775807L - 1L;
    }

    /*
     * ParseDec - Decimal digits into mag. False on a non-digit, on emptiness, or on a magnitude past 64 bits.
     */
    private bool func ParseDec(String s, ref uint64 mag) {
        if (s.Length() == 0) { return false; }
        let uint64 max = 18446744073709551615u;
        let uint64 acc = 0 as uint64;
        let int i = 0;
        while (i < s.Length()) {
            let char c = s.CharAt(i);
            if (!Char.IsDigit(c)) { return false; }
            let uint64 d = (Char.DigitValue(c)) as uint64;
            if (acc > (max - d) / (10 as uint64)) { return false; }
            acc = acc * (10 as uint64) + d;
            i = i + 1;
        }
        mag = acc;
        return true;
    }

    /*
     * ParseHex - Hex digits into mag, the same way, without the '0x' prefix
     */
    private bool func ParseHex(String s, ref uint64 mag) {
        if (s.Length() == 0) { return false; }
        let uint64 max = 18446744073709551615u;
        let uint64 acc = 0 as uint64;
        let int i = 0;
        while (i < s.Length()) {
            let char c = s.CharAt(i);
            if (!Char.IsHexDigit(c)) { return false; }
            let uint64 d = (Char.HexValue(c)) as uint64;
            if (acc > (max - d) / (16 as uint64)) { return false; }
            acc = acc * (16 as uint64) + d;
            i = i + 1;
        }
        mag = acc;
        return true;
    }

    /*
     * FloatType - The canonical Gata spelling of a floating-point literal: float for an f/F suffix, double otherwise
     */
    public String func FloatType(String raw) {
        if (raw.Length() > 0) {
            let char last = raw.CharAt(raw.Length() - 1);
            if (last == 'f' || last == 'F') { return "float"; }
        }
        return "double";
    }

    /*
     * InferFieldTypeSpec - The type a field's initializer infers, or None.
     */
    public Optional[TypeSpec] func InferFieldTypeSpec(Optional[Expr] init) {
        match (init) {
            case None { return Optional[TypeSpec].None(); }
            case Some(e) { return Literals.InferFrom(e); }
        }
    }

    /*
     * InferFrom - InferFieldTypeSpec over an expression that is known to be present
     */
    private Optional[TypeSpec] func InferFrom(Expr e) {
        match (e) {
            case IntLitExpr(x) {
                match (Literals.ParseInt(x.value)) {
                    case Parsed(v, ty, ct) { return Optional.Some(Specs.NamedAt(ty, x.span)); }
                    case Bad { return Optional[TypeSpec].None(); }
                }
            }
            case FloatLitExpr(x) {
                return Optional.Some(Specs.NamedAt(Literals.FloatType(x.value), x.span));
            }
            case BoolLitExpr(x) { return Optional.Some(Specs.NamedAt("bool", x.span)); }
            case CharLitExpr(x) { return Optional.Some(Specs.NamedAt("char", x.span)); }
            case StrLitExpr(x) { return Optional.Some(Specs.NamedAt(BuiltinTypes.Str(), x.span)); }
            case UnaryExpr(x) {
                if (x.op != UnOp.Neg) { return Optional[TypeSpec].None(); }
                match (x.operand) {
                    case IntLitExpr(y) { return Literals.InferFrom(x.operand); }
                    case FloatLitExpr(y) { return Literals.InferFrom(x.operand); }
                    default { return Optional[TypeSpec].None(); }
                }
            }
            default { return Optional[TypeSpec].None(); }
        }
    }
}



/*
 * A lexical scope chain for locals: what is declared, at what type, and whether by reference.
 */
class ScopeStack {
    public Optional[ScopeStack] parent;
    public bool isParams;
    StringMap[IrType] vars;
    StringSet refs;

    func _init(Optional[ScopeStack] parent, bool isParams) {
        self.parent = parent;
        self.isParams = isParams;
        self.vars = new StringMap[IrType]();
        self.refs = new StringSet();
    }

    /*
     * Push - A nested scope. isParams marks the one holding a function's parameters.
     */
    public ScopeStack func Push(bool isParams) {
        return new ScopeStack(Optional.Some(self), isParams);
    }

    /*
     * Declare - Binds a name in this scope
     */
    public void func Declare(String name, IrType type, bool isRef) {
        self.vars.Put(name, type);
        if (isRef) { self.refs.AddNew(name); }
    }

    /*
     * DeclaredHere - True when this exact scope already binds the name
     */
    public bool func DeclaredHere(String name) { return self.vars.Has(name); }

    /*
     * CollidesWithParam - True when a parameter scope directly enclosing this one binds the name.
     */
    public bool func CollidesWithParam(String name) {
        let ScopeStack s = self;
        while (true) {
            if (s.isParams) { return s.DeclaredHere(name); }
            match (s.parent) {
                case Some(p) { s = p; }
                case None { return false; }
            }
        }
    }

    /*
     * ShadowsOuter - True when some ENCLOSING scope binds the name
     */
    public bool func ShadowsOuter(String name) {
        match (self.parent) {
            case None { return false; }
            case Some(p) {
                let ScopeStack s = p;
                while (true) {
                    if (s.DeclaredHere(name)) { return true; }
                    match (s.parent) {
                        case Some(q) { s = q; }
                        case None { return false; }
                    }
                }
            }
        }
    }

    /*
     * Lookup - The type bound to a name, searching outward
     */
    public Optional[IrType] func Lookup(String name) {
        let ScopeStack s = self;
        while (true) {
            match (s.vars.Find(name)) {
                case Some(t) { return Optional.Some(t); }
                case None { }
            }
            match (s.parent) {
                case Some(p) { s = p; }
                case None { return Optional[IrType].None(); }
            }
        }
    }

    /*
     * IsRef - True when the name was declared as a by-reference parameter
     */
    public bool func IsRef(String name) {
        let ScopeStack s = self;
        while (true) {
            if (s.DeclaredHere(name)) { return s.refs.Has(name); }
            match (s.parent) {
                case Some(p) { s = p; }
                case None { return false; }
            }
        }
    }
}



/*
 * Everything the resolver needs to know about WHERE it is: which file and function, which class if
 * any, whether the surrounding code is static or unsafe, and how a failure would be handled.
 */
class ResolveCtx {
    public String file;
    public String curClass;
    public String curFunc;
    public bool isStatic;
    public bool inUnsafe;
    public bool inTry;
    public String tryLabel;
    public bool inThrowsFunc;
    public bool catchWrapped;
    public bool inDefer;
    public Realm realmKind;
    public ScopeStack locals;

    // Set inside an inline catch handler, and the type an 'assign' there must produce
    public Optional[IrType] assignType;

    // The type this expression is being resolved INTO, when there is one
    public Optional[IrType] expected;

    // The enclosing function's return type, for a 'return' to check against
    public Optional[IrType] retType;

    // How many loops enclose this point, so 'break' outside one is reportable
    public int loopDepth;

    // Inside a process variable's initialiser, where a catch handler may not 'return'
    public bool inProcessInit;

    func _init(String file) {
        self.file = file;
        self.curClass = "";
        self.curFunc = "";
        self.isStatic = false;
        self.inUnsafe = false;
        self.inTry = false;
        self.tryLabel = "";
        self.inThrowsFunc = false;
        self.catchWrapped = false;
        self.inDefer = false;
        self.realmKind = Realm.None;
        self.locals = new ScopeStack(Optional[ScopeStack].None(), false);
        self.assignType = Optional[IrType].None();
        self.expected = Optional[IrType].None();
        self.retType = Optional[IrType].None();
        self.loopDepth = 0;
        self.inProcessInit = false;
    }

    /*
     * Clone - A copy sharing the same locals chain.
     */
    public ResolveCtx func Clone() {
        let ResolveCtx c = new ResolveCtx(self.file);
        c.curClass = self.curClass;
        c.curFunc = self.curFunc;
        c.isStatic = self.isStatic;
        c.inUnsafe = self.inUnsafe;
        c.inTry = self.inTry;
        c.tryLabel = self.tryLabel;
        c.inThrowsFunc = self.inThrowsFunc;
        c.catchWrapped = self.catchWrapped;
        c.inDefer = self.inDefer;
        c.realmKind = self.realmKind;
        c.locals = self.locals;
        c.assignType = self.assignType;
        c.expected = self.expected;
        c.retType = self.retType;
        c.loopDepth = self.loopDepth;
        c.inProcessInit = self.inProcessInit;
        return c;
    }

    public ResolveCtx func WithClass(String c) { let ResolveCtx x = self.Clone(); x.curClass = c; return x; }
    public ResolveCtx func WithFunc(String f) { let ResolveCtx x = self.Clone(); x.curFunc = f; return x; }
    public ResolveCtx func WithStatic(bool s) { let ResolveCtx x = self.Clone(); x.isStatic = s; return x; }
    public ResolveCtx func WithUnsafe(bool u) { let ResolveCtx x = self.Clone(); x.inUnsafe = u; return x; }
    public ResolveCtx func WithThrowsFunc(bool t) { let ResolveCtx x = self.Clone(); x.inThrowsFunc = t; return x; }
    public ResolveCtx func WithRealm(Realm r) { let ResolveCtx x = self.Clone(); x.realmKind = r; return x; }
    public ResolveCtx func WithCatchWrapped() { let ResolveCtx x = self.Clone(); x.catchWrapped = true; return x; }
    public ResolveCtx func WithDefer() { let ResolveCtx x = self.Clone(); x.inDefer = true; return x; }
    public ResolveCtx func WithLoop() { let ResolveCtx x = self.Clone(); x.loopDepth = self.loopDepth + 1; return x; }
    public ResolveCtx func WithRetType(IrType r) { let ResolveCtx x = self.Clone(); x.retType = Optional.Some(r); return x; }
    public ResolveCtx func WithProcessInit() { let ResolveCtx x = self.Clone(); x.inProcessInit = true; return x; }
    public ResolveCtx func WithExpected(IrType e) { let ResolveCtx x = self.Clone(); x.expected = Optional.Some(e); return x; }
    public ResolveCtx func NoExpected() { let ResolveCtx x = self.Clone(); x.expected = Optional[IrType].None(); return x; }
    public ResolveCtx func NoCatchWrap() { let ResolveCtx x = self.Clone(); x.catchWrapped = false; x.expected = Optional[IrType].None(); return x; }

    /*
     * WithTry - Inside a try block, whose label a throw jumps to
     */
    public ResolveCtx func WithTry(String label) {
        let ResolveCtx x = self.Clone();
        x.inTry = true;
        x.tryLabel = label;
        return x;
    }

    /*
     * WithCatchHandler - Inside an inline catch handler, which is where 'assign' is legal and the type it must supply
     */
    public ResolveCtx func WithCatchHandler(IrType assignType) {
        let ResolveCtx x = self.Clone();
        x.assignType = Optional.Some(assignType);
        return x;
    }

    /*
     * PushScope - A nested local scope
     */
    public ResolveCtx func PushScope(bool isParams) {
        let ResolveCtx x = self.Clone();
        x.locals = self.locals.Push(isParams);
        return x;
    }
}

/*
 * A generic free-function template, kept whole until a call site says what to stamp it as.
 */
class FuncTemplate {
    public FuncDecl decl;
    public String file;
    public Realm realmKind;
    public bool isPrivate;
    func _init(FuncDecl decl, String file, Realm realmKind, bool isPrivate) {
        self.decl = decl;
        self.file = file;
        self.realmKind = realmKind;
        self.isPrivate = isPrivate;
    }
}

/*
 * A generic method template on a class or module, keyed by owner and name
 */
class MethodTemplate {
    public MethodDecl decl;
    public String file;
    public Realm realmKind;
    func _init(MethodDecl decl, String file, Realm realmKind) {
        self.decl = decl;
        self.file = file;
        self.realmKind = realmKind;
    }
}

/*
 * One queued stamping of a generic free function.
 */
class GenericJob {
    public FuncDecl decl;
    public String file;
    public Realm realmKind;
    public StringMap[TypeSpec] binds;
    public String mangled;
    public StringSet requestScope;
    func _init(FuncDecl decl, String file, Realm realmKind, StringMap[TypeSpec] binds,
               String mangled, StringSet requestScope) {
        self.decl = decl;
        self.file = file;
        self.realmKind = realmKind;
        self.binds = binds;
        self.mangled = mangled;
        self.requestScope = requestScope;
    }
}

/*
 * One queued stamping of a generic method, which also remembers what it hangs off
 */
class GenericMethodJob {
    public MethodDecl decl;
    public String owner;
    public String file;
    public Realm realmKind;
    public StringMap[TypeSpec] binds;
    public String mangled;
    public StringSet requestScope;
    func _init(MethodDecl decl, String owner, String file, Realm realmKind,
               StringMap[TypeSpec] binds, String mangled, StringSet requestScope) {
        self.decl = decl;
        self.owner = owner;
        self.file = file;
        self.realmKind = realmKind;
        self.binds = binds;
        self.mangled = mangled;
        self.requestScope = requestScope;
    }
}

/*
 * The pass itself. One instance per build. Call Resolve once.
 */
class TypeResolver {
    SymbolTable sym;
    StringSet hasInit;
    StringSet nativeStructs;
    StringSet opaqueFieldClasses;
    StringMap[StringSet] visible;
    StringMap[String] genericRequestFile;
    StringMap[StringSet] seedScopes;
    bool releaseMode;

    // Public because the analysis walkers below, which can't be nested inside this class,
    // report and mangle through them
    public DiagnosticBag diag;
    public Mangler mangler;

    // The interning table every type in the emitted IR comes from. The resolver owns it, and the
    // module it produces carries the same one, so structural identity holds across the backend.
    public IrTypeTable t;

    // Modules visible to the file being resolved, and the same before any per-item widening
    StringSet scope;
    StringSet fileScope;

    // The stamped instance whose body is being resolved, "" at top level.
    String curInstance;

    // Every distinct fixed-array and function-pointer type this module names.
    List[IrType] arrays;
    StringSet arraysSeen;
    List[IrType] funcPtrTypes;
    StringSet funcPtrSeen;

    int tmpSeq;
    int labelSeq;

    // Generic templates, kept whole until a call site says what to stamp them as
    StringMap[List[FuncTemplate]] funcTemplates;
    StringMap[MethodTemplate] methodTemplates;

    // Instantiations this pass needed but could not find, because they only became concrete while
    // stamping a generic function or method
    public List[GenericSeed] pendingInstances;

    // The stamping worklists, and what has already been stamped
    List[GenericJob] genericQueue;
    List[GenericMethodJob] genericMethodQueue;
    StringSet genericSeen;

    // Templates some call site actually instantiated, so a never-used one can be told apart
    StringSet usedFuncTemplates;
    StringSet usedMethodTemplates;

    // Names already reported as wrong-kind or not-visible, keyed file|name. Both diagnostics
    // explain a name's whole meaning instead of one use of it, so they are worth saying once.
    StringSet wrongKind;
    StringSet notVisible;

    // Process variables, keyed by the qualified name the ScopeBinder rewrote every use to, plus
    // the ones whose initialiser has not run yet and the one currently being initialised
    StringMap[IrExpr] processState;
    StringSet processStateNames;
    StringMap[String] processStatePending;
    String processStateCurrent;

    // Whether a union stores a managed value, and whether the walk that decided stood on a cycle
    StringMap[bool] managedUnionCache;
    bool cycleCut;

    func _init(SymbolTable sym, StringSet hasInit, StringSet nativeStructs, StringSet opaqueFieldClasses, StringMap[StringSet] visible,
               StringMap[String] genericRequestFile, StringMap[StringSet] seedScopes, bool releaseMode, DiagnosticBag diag, Mangler mangler) {
        self.sym = sym;
        self.hasInit = hasInit;
        self.nativeStructs = nativeStructs;
        self.opaqueFieldClasses = opaqueFieldClasses;
        self.visible = visible;
        self.genericRequestFile = genericRequestFile;
        self.seedScopes = seedScopes;
        self.releaseMode = releaseMode;
        self.diag = diag;
        self.mangler = mangler;
        self.t = new IrTypeTable();
        self.scope = new StringSet();
        self.fileScope = new StringSet();
        self.curInstance = "";
        self.arrays = new List[IrType]();
        self.arraysSeen = new StringSet();
        self.funcPtrTypes = new List[IrType]();
        self.funcPtrSeen = new StringSet();
        self.tmpSeq = 0;
        self.labelSeq = 0;
        self.funcTemplates = new StringMap[List[FuncTemplate]]();
        self.methodTemplates = new StringMap[MethodTemplate]();
        self.pendingInstances = new List[GenericSeed]();
        self.genericQueue = new List[GenericJob]();
        self.genericMethodQueue = new List[GenericMethodJob]();
        self.genericSeen = new StringSet();
        self.usedFuncTemplates = new StringSet();
        self.usedMethodTemplates = new StringSet();
        self.wrongKind = new StringSet();
        self.notVisible = new StringSet();
        self.processState = new StringMap[IrExpr]();
        self.processStateNames = new StringSet();
        self.processStatePending = new StringMap[String]();
        self.processStateCurrent = "";
        self.managedUnionCache = new StringMap[bool]();
        self.cycleCut = false;
    }

    /*
     * ClassInScope - True when a class name is declared in a module the current file imports
     */
    bool func ClassInScope(String name) {
        match (self.sym.ClassModule(name)) {
            case Some(m) { return self.scope.Has(m); }
            case None { return false; }
        }
    }

    /*
     * FuncInScope - True when a free-function symbol is in scope for the current file
     */
    bool func FuncInScope(Optional[Symbol] f) {
        match (f) {
            case Some(s) { return self.scope.Has(s.declFile); }
            case None { return false; }
        }
    }

    /*
     * LookupFreeFuncVisible - A free function, preferring a registration this file can see.
     */
    Optional[Symbol] func LookupFreeFuncVisible(String name) {
        let Optional[Symbol] f = self.sym.LookupFreeFunc(name);
        match (f) {
            case None { return f; }
            case Some(s) {
                if (self.scope.Has(s.declFile)) { return f; }
                let List[Symbol] cands = self.sym.FuncDeclarations(name);
                let int i = 0;
                while (i < cands.Length()) {
                    let Symbol c = cands.Get(i);
                    if (!self.SigIsEntry(c) && self.scope.Has(c.declFile)) {
                        return Optional.Some(c);
                    }
                    i = i + 1;
                }
                return f;
            }
        }
    }

    /*
     * SigIsEntry - True when a symbol carries an entry-point signature
     */
    bool func SigIsEntry(Symbol s) {
        match (s.sig) { case Some(g) { return g.isEntry; } case None { return false; } }
    }

    /*
     * SigOf - A symbol's signature, or None
     */
    Optional[MethodSig] func SigOf(Optional[Symbol] s) {
        match (s) { case Some(x) { return x.sig; } case None { return Optional[MethodSig].None(); } }
    }

    /*
     * Tmp - A unique temporary name. The '__' prefix is reserved against author-written locals
     * precisely so these can never collide with one.
     */
    String func Tmp(String prefix) {
        let String n = prefix + Int.ToString(self.tmpSeq);
        self.tmpSeq = self.tmpSeq + 1;
        return n;
    }

    /*
     * Label - A unique label name, for the goto a try block lowers to
     */
    String func Label(String prefix) {
        let String n = prefix + Int.ToString(self.labelSeq);
        self.labelSeq = self.labelSeq + 1;
        return n;
    }

    /*
     * Arr - The fixed-array type for an element type and size, recording it the first time this module names it
     */
    IrType func Arr(IrType elem, int size) {
        let IrType a = self.t.Array(elem, size);
        if (self.arraysSeen.AddNew(Types.Key(a))) { self.arrays.Add(a); }
        return a;
    }

    /*
     * FnPtr - The function-pointer type for a signature, recording it the first time this module names it. 
     */
    IrType func FnPtr(IrType ret, List[IrType] ps) {
        let IrType f = self.t.FuncPtr(ret, ps);
        if (self.funcPtrSeen.AddNew(Types.Key(f))) { self.funcPtrTypes.Add(f); }
        return f;
    }

    /*
     * Poison - The value an expression takes once the reason it could not be resolved has been reported.
     */
    IrExpr func Poison(TextSpan span) {
        let IrDefault d = new IrDefault(self.t.Error());
        d.span = span;
        return IrExpr.IrDefault(d);
    }

    /*
     * IsNum - True for any numeric primitive, bool included (it is integral, rank 1)
     */
    bool func IsNum(IrType ty) { return Types.IsNumeric(ty) || Types.IsFloat(ty); }

    /*
     * IsArith - Numeric, but not bool: what '+' and friends accept
     */
    bool func IsArith(IrType ty) {
        if (!self.IsNum(ty)) { return false; }
        match (ty) { case IrPrimType(p) { return p.cName != "bool"; } default { return true; } }
    }

    /*
     * IsInteger - True for an integer primitive, which is what the bitwise operators require
     */
    bool func IsInteger(IrType ty) {
        match (ty) {
            case IrPrimType(p) { return PrimTypes.IsIntCanon(p.cName); }
            default { return false; }
        }
    }

    /*
     * NumRank - The promotion rank of a type. Ranks live in PrimTypes with each primitive's other
     * facts, so widening cannot disagree with the table.
     */
    int func NumRank(IrType ty) {
        match (ty) { case IrPrimType(p) { return PrimTypes.Rank(p.cName); } default { return 4; } }
    }

    /*
     * IsOpaqueStruct - True when the class was declared as a native type with no Gata-visible
     * fields
     */
    bool func IsOpaqueStruct(String cls) { return self.nativeStructs.Has(cls); }

    /*
     * HasOpaqueFields - True when the class has either a native struct body or a raw C 'fields block. 
     */
    bool func HasOpaqueFields(String cls) {
        return self.nativeStructs.Has(cls) || self.opaqueFieldClasses.Has(cls);
    }

    /*
     * Describe - A type as a human reads it, for diagnostics.
     */
    String func Describe(IrType ty) {
        match (ty) {
            case IrVoidType(v) { return "void"; }
            case IrPrimType(p) { return p.cName; }
            case IrClassRef(c) { return self.mangler.DisplayName(c.className); }
            case IrPtrType(p) { return self.Describe(p.inner) + "*"; }
            case IrArrayType(a) { return "[" + Int.ToString(a.size) + "]" + self.Describe(a.elem); }
            case IrResultType(r) { return "throws " + self.Describe(r.inner); }
            case IrFuncPtrType(f) { return self.DescribeFuncPtr(f); }
            case IrUnionType(u) { return self.mangler.DisplayName(u.name); }
            case IrEnumType(e) { return self.mangler.DisplayName(e.name); }
            default { return self.mangler.CType(ty); }
        }
    }

    /*
     * DescribeFuncPtr - A function-pointer type spelled the way it is written in source
     */
    String func DescribeFuncPtr(IrFuncPtrType f) {
        let StringBuilder sb = new StringBuilder();
        sb.Put("func(");
        let int i = 0;
        while (i < f.params.Length()) {
            if (i > 0) { sb.Put(", "); }
            sb.Put(self.Describe(f.params.Get(i)));
            i = i + 1;
        }
        sb.Put(") -> ");
        sb.Put(self.Describe(f.ret));
        return sb.ToString();
    }

    /*
     * DescribeArgs - An argument list's types, for an overload diagnostic
     */
    String func DescribeArgs(List[IrExpr] args) {
        let StringBuilder sb = new StringBuilder();
        let int i = 0;
        while (i < args.Length()) {
            if (i > 0) { sb.Put(", "); }
            sb.Put(self.Describe(Exprs2.TypeOf(args.Get(i))));
            i = i + 1;
        }
        return sb.ToString();
    }

    /*
     * MaxSeedDepth - How deeply a type argument may nest before an instantiation stops being created on demand.
     */
    int func MaxSeedDepth() { return 6; }

    /*
     * SeedDepth - Nesting depth of an already-mangled instance name, walked the same way TrySplitInstance walks it
     */
    int func SeedDepth(String mangled) {
        let int depth = 1;
        let String cur = mangled;
        while (true) {
            match (self.mangler.TrySplitInstance(cur)) {
                case None { return depth; }
                case Some(k) {
                    if (GK.Args(k).Length() == 0) { return depth; }
                    depth = depth + 1;
                    if (depth > self.MaxSeedDepth() + 1) { return depth; }
                    cur = GK.Args(k).Get(0);
                }
            }
        }
    }

    /*
     * SpecDepth - Nesting depth of a written type spec
     */
    int func SpecDepth(NamedSpec s) {
        let int deepest = 0;
        let int i = 0;
        while (i < s.args.Length()) {
            let int d = self.SpecDepth(s.args.Get(i));
            if (d > deepest) { deepest = d; }
            i = i + 1;
        }
        return deepest + 1;
    }

    /*
     * Sp - A spec node's own span, falling back to the declaration's when the node was
     * synthesized without one.
     */
    TextSpan func Sp(TypeSpec ty, TextSpan fallback) {
        let TextSpan s = Specs.Span(ty);
        return TS.IsNone(s) ? fallback : s;
    }

    /*
     * CheckType - Validates that a type spec names real, in-scope types, node by node
     */
    void func CheckType(Optional[TypeSpec] ty, ResolveCtx ctx, TextSpan span, bool allowVoid) {
        match (ty) {
            case None { }
            case Some(x) { self.CheckTypeSpec(x, ctx, span, allowVoid); }
        }
    }

    /*
     * CheckTypeSpec - CheckType over a spec known to be present
     */
    void func CheckTypeSpec(TypeSpec ty, ResolveCtx ctx, TextSpan span, bool allowVoid) {
        match (ty) {
            case FuncSpec(f) {
                let int i = 0;
                while (i < f.params.Length()) {
                    self.CheckTypeSpec(f.params.Get(i), ctx, self.Sp(f.params.Get(i), span), false);
                    i = i + 1;
                }
                self.CheckTypeSpec(f.ret, ctx, self.Sp(f.ret, span), true);
            }
            case ArraySpec(a) {
                let int64 n = Literals.IntValue(a.sizeText, 0L);
                if (n <= 0L) {
                    self.diag.Error(Codes.UndefinedType(), ctx.file, self.Sp(ty, span),
                        "invalid fixed-array size in '" + Specs.ToSpecString(ty) + "'");
                } else {
                    self.CheckTypeSpec(a.elem, ctx, self.Sp(a.elem, span), false);
                }
            }
            case PtrSpec(ptr) {
                let TypeSpec inner = ptr.inner;
                while (true) {
                    match (inner) { case PtrSpec(ip) { inner = ip.inner; } default { break; } }
                }
                match (inner) {
                    case NamedSpec(nm) {
                        if (nm.name == "void" && nm.args.Length() == 0) { return; }
                    }
                    default { }
                }
                self.CheckTypeSpec(inner, ctx, self.Sp(inner, span), false);
            }
            case NamedSpec(nm) { self.CheckNamedSpec(nm, ty, ctx, span, allowVoid); }
        }
    }

    /*
     * CheckNamedSpec - The named-type half of CheckType, which is where every "unknown type"
     * diagnostic and every deferred-instantiation seed comes from
     */
    void func CheckNamedSpec(NamedSpec nm, TypeSpec ty, ResolveCtx ctx, TextSpan span, bool allowVoid) {
        if (nm.name == Specs.Poison()) { return; }

        let String name = nm.Mangled();
        let TextSpan at = self.Sp(ty, span);

        if (name == "void") {
            if (!allowVoid) {
                self.diag.Error(Codes.UndefinedType(), ctx.file, at, "'void' is not a value type");
            }
            return;
        }
        if (PrimTypes.IsPrim(name)) { return; }
        if (BuiltinTypes.IsBuiltin(name)) { return; }
        if (self.sym.IsEnum(name)) { return; }
        if (self.sym.IsUnion(name)) { return; }
        if (self.ClassInScope(name)) { return; }

        if (self.sym.IsClass(name)) {
            let List[String] hints = new List[String]();
            self.AddInstantiationHint(hints, self.InstanceOrClass(ctx));
            self.diag.Error(Codes.UndefinedType(), ctx.file, at,
                "type '" + self.mangler.DisplayName(name) + "' is not in scope; import its module", hints);
            return;
        }

        if (self.ReportNotVisible("type", nm.name, ctx.file, at)) { return; }
        if (self.ReportWrongKind(Codes.UndefinedType(),
                nm.args.Length() > 0 ? "a generic type" : "a type", nm.name, ctx.file, at)) { return; }

        if (self.mangler.GenericFailed(name)) { return; }
        if (name.Contains(Types.MangledName(self.t.Error()))) {
            self.mangler.MarkGenericFailed(name);
            return;
        }

        if (nm.args.Length() == 0) {
            match (self.mangler.TrySplitInstance(name)) {
                case Some(k) {
                    if (self.SeedDepth(name) <= self.MaxSeedDepth()) {
                        self.SeedInstance(GK.Base(k), GK.Args(k), at, ctx.file);
                    }
                    let List[String] hints = new List[String]();
                    hints.Add("this instantiation is named over a generic function's own type " +
                              "parameter, and could not be created");
                    hints.Add("name it once outside any generic function, or give the enclosing " +
                              "function a concrete parameter type instead of a generic one");
                    self.diag.Error(Codes.UndefinedType(), ctx.file, at,
                        "'" + self.mangler.DisplayName(GK.Base(k)) + "[" +
                        self.DisplayList(GK.Args(k)) + "]' is never instantiated, so it cannot be used here",
                        hints);
                    self.mangler.MarkGenericFailed(name);
                    return;
                }
                case None { }
            }
        }

        if (nm.args.Length() > 0 && self.mangler.IsGenericTemplate(nm.name)) {
            let List[String] argNames = new List[String]();
            let int i = 0;
            while (i < nm.args.Length()) { argNames.Add(nm.args.Get(i).Mangled()); i = i + 1; }
            if (self.SpecDepth(nm) <= self.MaxSeedDepth()) {
                self.SeedInstance(nm.name, argNames, at, ctx.file);
            }
            let String written = self.Written(nm);
            let List[String] hints = new List[String]();
            hints.Add("'" + self.mangler.DisplayName(nm.name) + "' is a generic type used over a " +
                      "generic function's own type parameter, and this instantiation could not be created");
            hints.Add("name it once outside any generic function - 'let " + written +
                      " _seed = ...;' - or give the enclosing function a concrete parameter type " +
                      "instead of a generic one");
            self.diag.Error(Codes.UndefinedType(), ctx.file, at,
                "'" + written + "' is never instantiated, so it cannot be used here", hints);
            self.mangler.MarkGenericFailed(name);
            return;
        }

        let List[String] unknownHints = new List[String]();
        self.AddInstantiationHint(unknownHints, self.InstanceOrClass(ctx));
        self.diag.Error(Codes.UndefinedType(), ctx.file, at, "unknown type '" + self.Written(nm) + "'", unknownHints);
    }

    /*
     * SeedInstance - Records an instantiation a later round should create, carrying the scope in
     * force where it was named
     */
    void func SeedInstance(String base, List[String] args, TextSpan span, String file) {
        let GenericSeed g = new GenericSeed(base, args, span, file);
        g.scope = self.scope.ToList();
        self.pendingInstances.Add(g);
    }

    /*
     * DisplayList - Type arguments spelled the way the author wrote them, comma separated
     */
    String func DisplayList(List[String] args) {
        let List[String] out = new List[String]();
        let int i = 0;
        while (i < args.Length()) { out.Add(self.mangler.DisplayName(args.Get(i))); i = i + 1; }
        return String.Join(out, ", ");
    }

    /*
     * Written - A named spec as the author spelled it, never mangled
     */
    String func Written(NamedSpec nm) {
        if (nm.args.Length() == 0) { return self.mangler.DisplayName(nm.name); }
        let List[String] args = new List[String]();
        let int i = 0;
        while (i < nm.args.Length()) { args.Add(nm.args.Get(i).Mangled()); i = i + 1; }
        return self.mangler.DisplayName(nm.name) + "[" + self.DisplayList(args) + "]";
    }

    /*
     * InstanceOrClass - The stamped instance being resolved, else the enclosing class
     */
    String func InstanceOrClass(ResolveCtx ctx) {
        return self.curInstance.Length() > 0 ? self.curInstance : ctx.curClass;
    }

    /*
     * ResolveType - A written type spec as an IrType. Every type in the emitted IR comes from
     * here, so it's also where an unresolvable name becomes the error type instead of a crash.
     */
    public IrType func ResolveType(Optional[TypeSpec] ty) {
        match (ty) {
            case None { return self.t.Void(); }
            case Some(x) { return self.ResolveTypeSpec(x); }
        }
    }

    /*
     * ResolveTypeSpec - ResolveType over a spec known to be present
     */
    public IrType func ResolveTypeSpec(TypeSpec ty) {
        match (ty) {
            case FuncSpec(f) {
                let List[IrType] ps = new List[IrType]();
                let int i = 0;
                while (i < f.params.Length()) { ps.Add(self.ResolveTypeSpec(f.params.Get(i))); i = i + 1; }
                return self.FnPtr(self.ResolveTypeSpec(f.ret), ps);
            }
            case ArraySpec(a) {
                return self.Arr(self.ResolveTypeSpec(a.elem), Literals.IntValue(a.sizeText, 0L) as int);
            }
            case PtrSpec(p) { return self.t.Ptr(self.ResolveTypeSpec(p.inner)); }
            case NamedSpec(nm) { return self.ResolveNamed(nm); }
        }
    }

    /*
     * ResolveNamed - The named-type half of ResolveType
     */
    IrType func ResolveNamed(NamedSpec nm) {
        if (nm.name == Specs.Poison()) { return self.t.Error(); }
        let String name = nm.Mangled();
        if (name == "void") { return self.t.Void(); }

        if (BuiltinTypes.IsBuiltin(name)) {
            match (self.sym.ResolveBuiltinType(name, self.t)) {
                case Some(bt) { return bt; }
                case None {
                    if (name == BuiltinTypes.Str()) { return self.t.Str(); }
                    return self.t.ClassRef(name);
                }
            }
        }
        if (PrimTypes.IsPrim(name)) { return self.t.Prim(name); }
        if (self.sym.IsEnum(name)) { return self.t.EnumType(name); }
        if (self.sym.IsUnion(name)) { return self.t.UnionType(name); }
        if (self.sym.IsClass(name)) { return self.t.ClassRef(name); }
        return self.t.Error();
    }

    /*
     * CheckParams - Rejects two parameters of one name, and any name the compiler reserves
     */
    void func CheckParams(List[Param] ps, ResolveCtx ctx) {
        let StringSet seen = new StringSet();
        let int i = 0;
        while (i < ps.Length()) {
            let Param p = ps.Get(i);
            if (!seen.AddNew(p.name)) {
                self.diag.Error(Codes.DuplicateName(), ctx.file, p.span, "duplicate parameter '" + p.name + "'");
            }
            self.CheckNotReservedLocal(p.name, p.span, "parameter", ctx);
            i = i + 1;
        }
    }

    /*
     * CheckNotReservedLocal - Rejects a local or parameter whose name the compiler also generates
     * for its own temporaries.
     */
    void func CheckNotReservedLocal(String name, TextSpan span, String what, ResolveCtx ctx) {
        if (!Mangle.IsReservedLocal(name)) { return; }
        let List[String] hints = new List[String]();
        hints.Add("that prefix belongs to the temporaries lowering introduces, which land in this " + "same C scope");
        let String trimmed = name;
        while (trimmed.Length() > 0 && trimmed.CharAt(0) == '_') {
            trimmed = trimmed.Substring(1, trimmed.Length() - 1);
        }
        hints.Add("one underscore is yours: '_" + trimmed + "'");
        self.diag.Error(Codes.DuplicateName(), ctx.file, span, "a " + what + " name cannot begin with '__'", hints);
    }

    /*
     * CheckArgCount - Reports an argument count that doesn't match the signature
     */
    void func CheckArgCount(Optional[MethodSig] sig, int argCount, String display, ResolveCtx ctx, TextSpan span) {
        match (sig) {
            case None { }
            case Some(g) {
                if (g.params.Length() != argCount) {
                    self.diag.Error(Codes.WrongArgCount(), ctx.file, span,
                        "'" + display + "' expects " + Int.ToString(g.params.Length()) +
                        " argument(s), got " + Int.ToString(argCount));
                }
            }
        }
    }

    /*
     * ArgConvCost - What it costs to pass an argument where a parameter of type 'to' is wanted.
     */
    int func ArgConvCost(IrExpr arg, IrType to) {
        let IrType from = Exprs2.TypeOf(arg);
        if (Types.IsError(from) || Types.IsError(to)) { return 0; }
        match (arg) {
            case IrLitNull(n) { return self.IsRefLike(to) ? 0 : -1; }
            default { }
        }
        if (Types.Same(from, to)) { return 0; }
        if (self.IsNum(from) && self.IsNum(to)) {
            return self.NumRank(from) <= self.NumRank(to) ? 1 : 2;
        }
        if (Types.IsString(from) && Types.IsString(to)) { return 0; }
        if (self.PtrCompatible(from, to)) { return 1; }
        return -1;
    }

    /*
     * IsRefLike - True for the types 'null' may be stored in
     */
    bool func IsRefLike(IrType ty) {
        match (ty) {
            case IrClassRef(c) { return true; }
            case IrPtrType(p) { return true; }
            case IrFuncPtrType(f) { return true; }
            default { return false; }
        }
    }

    /*
     * PtrCompatible - Pointer covariance: same pointee, or either side void*
     */
    bool func PtrCompatible(IrType from, IrType to) {
        match (from) {
            case IrPtrType(fp) {
                match (to) {
                    case IrPtrType(tp) {
                        return Types.Same(fp.inner, tp.inner) || Types.IsVoid(fp.inner) || Types.IsVoid(tp.inner);
                    }
                    default { return false; }
                }
            }
            default { return false; }
        }
    }

    /*
     * MatchCost - The total conversion cost of an argument list against a signature, or -1 when
     * the count differs or any one argument cannot convert
     */
    int func MatchCost(MethodSig sig, List[IrExpr] args) {
        if (sig.params.Length() != args.Length()) { return -1; }
        let int total = 0;
        let int i = 0;
        while (i < args.Length()) {
            let int c = self.ArgConvCost(args.Get(i), self.ResolveTypeSpec(sig.params.Get(i).type));
            if (c < 0) { return -1; }
            total = total + c;
            i = i + 1;
        }
        return total;
    }

    /*
     * ChooseOverload - The best-matching candidate for an argument list.
     */
    Optional[Symbol] func ChooseOverload(List[Symbol] cands, Optional[Symbol] primary,
                                         List[IrExpr] args, String display, ResolveCtx ctx, TextSpan span) {
        if (cands.Length() <= 1) {
            match (primary) {
                case Some(p) { self.CheckArgCount(p.sig, args.Length(), display, ctx, span); }
                case None { }
            }
            return primary;
        }

        let Optional[Symbol] best = Optional[Symbol].None();
        let int bestCost = 2147483647;
        let bool tie = false;
        let int i = 0;
        while (i < cands.Length()) {
            let Symbol c = cands.Get(i);
            match (c.sig) {
                case None { }
                case Some(g) {
                    let int cost = self.MatchCost(g, args);
                    if (cost >= 0) {
                        let bool first = IsNone(best);
                        if (first || cost < bestCost) {
                            bestCost = cost;
                            best = Optional.Some(c);
                            tie = false;
                        } else if (cost == bestCost) {
                            match (best) {
                                case Some(b) { if (c.cName != b.cName) { tie = true; } }
                                case None { }
                            }
                        }
                    }
                }
            }
            i = i + 1;
        }

        if (IsNone(best)) {
            self.diag.Error(Codes.NoMatchingOverload(), ctx.file, span,
                "no overload of '" + display + "' matches (" + self.DescribeArgs(args) + ")");
            return Optional[Symbol].None();
        }
        if (tie) {
            self.diag.Error(Codes.AmbiguousOverload(), ctx.file, span,
                "call to '" + display + "' is ambiguous for (" + self.DescribeArgs(args) + ")");
        }
        return best;
    }

    /*
     * Assignable - True when a value may be stored in a target of the given type, allowing
     * implicit widening, a literal into anything it fits, null into a reference, and pointer
     * covariance. Narrowing is never implicit.
     */
    bool func Assignable(IrExpr value, IrType to) {
        let IrType from = Exprs2.TypeOf(value);
        if (Types.IsError(from) || Types.IsError(to)) { return true; }
        match (value) {
            case IrLitNull(n) { return self.IsRefLike(to); }
            default { }
        }
        if (Types.Same(from, to)) { return true; }
        if (Types.IsVoid(to)) { return false; }

        let bool isCharLit = false;
        match (value) { case IrLitChar(c) { isCharLit = true; } default { } }
        if ((isCharLit || IsSome(self.LiteralValue(value))) && self.IsNum(to)) { return true; }
        match (value) {
            case IrLitFloat(f) { if (Types.IsFloat(to)) { return true; } }
            default { }
        }

        if (self.IsNum(from) && self.IsNum(to)) { return self.NumRank(from) <= self.NumRank(to); }
        if (Types.IsString(from) && Types.IsString(to)) { return true; }
        return self.PtrCompatible(from, to);
    }

    /*
     * LiteralValue - The constant an expression denotes when it's an integer literal, optionally
     * negated. Only those two shapes: anything else may depend on values this pass cannot see.
     */
    Optional[int64] func LiteralValue(IrExpr e) {
        match (e) {
            case IrLitInt(li) { return Optional.Some(li.value); }
            case IrUnaryOp(u) {
                if (u.op != UnOp.Neg) { return Optional[int64].None(); }
                match (u.operand) {
                    case IrLitInt(li) { return Optional.Some(0L - li.value); }
                    default { return Optional[int64].None(); }
                }
            }
            default { return Optional[int64].None(); }
        }
    }

    /*
     * CheckAssign - Reports a value that can't be stored in the target type.
     */
    void func CheckAssign(IrExpr value, IrType target, String what, ResolveCtx ctx, String code) {
        match (Exprs2.TypeOf(value)) { case IrResultType(r) { return; } default { } }
        match (target) { case IrResultType(r) { return; } default { } }

        if (!self.Assignable(value, target)) {
            self.diag.Error(code, ctx.file, Exprs2.SpanOf(value),
                "cannot assign '" + self.Describe(Exprs2.TypeOf(value)) + "' to " + what +
                " of type '" + self.Describe(target) + "'");
            return;
        }
        self.CheckLiteralFits(value, target, what, ctx);
    }

    /*
     * CheckLiteralFits - Rejects an integer literal too large for the type it is stored in.
     */
    void func CheckLiteralFits(IrExpr value, IrType target, String what, ResolveCtx ctx) {
        match (self.LiteralValue(value)) {
            case None { }
            case Some(n) {
                match (target) {
                    case IrPrimType(pt) {
                        let int bits = PrimTypes.IntBits(pt.cName);
                        if (bits == 0 || bits == 1 || bits == 64) { return; }
                        let bool unsigned = PrimTypes.IsUnsignedCanon(pt.cName);
                        let int64 lo = self.RangeLo(bits, unsigned);
                        let int64 hi = self.RangeHi(bits, unsigned);
                        if (n >= lo && n <= hi) { return; }
                        let List[String] hints = new List[String]();
                        hints.Add("'" + self.Describe(target) + "' holds " + Long.ToString(lo) +
                                  " to " + Long.ToString(hi) + "; the conversion is silent, so this " +
                                  "would store " + Long.ToString(self.Truncate(n, bits, unsigned)));
                        hints.Add("widen the type, or write the value you meant");
                        self.diag.Error(Codes.TypeMismatch(), ctx.file, Exprs2.SpanOf(value),
                            Long.ToString(n) + " does not fit in '" + self.Describe(target) +
                            "', the type of " + what, hints);
                    }
                    default { }
                }
            }
        }
    }

    /*
     * RangeLo - The lowest value an integer primitive of this width holds
     */
    int64 func RangeLo(int bits, bool unsigned) {
        if (unsigned) { return 0L; }
        return 0L - (1L << (bits - 1));
    }

    /*
     * RangeHi - The highest value an integer primitive of this width holds
     */
    int64 func RangeHi(int bits, bool unsigned) {
        if (unsigned) { return (1L << bits) - 1L; }
        return (1L << (bits - 1)) - 1L;
    }

    /*
     * Truncate - What C would actually store, for the hint
     */
    int64 func Truncate(int64 n, int bits, bool unsigned) {
        let uint64 all = 18446744073709551615u;
        let uint64 mask = bits == 64 ? all : ((1u as uint64) << bits) - (1 as uint64);
        let uint64 masked = (n as uint64) & mask;
        if (unsigned || bits == 64) { return masked as int64; }
        let uint64 signBit = (1u as uint64) << (bits - 1);
        if ((masked & signBit) != (0 as uint64)) {
            return (masked as int64) - ((1u as uint64) << bits) as int64;
        }
        return masked as int64;
    }

    /*
     * ComparableEq - True when two expressions may be compared with == or !=
     */
    bool func ComparableEq(IrExpr l, IrExpr r) {
        let IrType a = Exprs2.TypeOf(l);
        let IrType b = Exprs2.TypeOf(r);
        if (Types.IsError(a) || Types.IsError(b)) { return true; }

        let bool lNull = false;
        let bool rNull = false;
        match (l) { case IrLitNull(x) { lNull = true; } default { } }
        match (r) { case IrLitNull(x) { rNull = true; } default { } }
        if (lNull || rNull) { return self.IsRefLike(lNull ? b : a); }

        if (self.IsNum(a) && self.IsNum(b)) { return true; }
        if (Types.IsString(a) && Types.IsString(b)) { return true; }
        return self.SameNamedKind(a, b);
    }

    /*
     * SameNamedKind - True when two types are the same pointer, class, enum, union or function pointer.
     */
    bool func SameNamedKind(IrType a, IrType b) {
        match (a) {
            case IrPtrType(x) { match (b) { case IrPtrType(y) { return true; } default { return false; } } }
            case IrClassRef(x) {
                match (b) { case IrClassRef(y) { return x.className == y.className; } default { return false; } }
            }
            case IrEnumType(x) {
                match (b) { case IrEnumType(y) { return x.name == y.name; } default { return false; } }
            }
            case IrUnionType(x) {
                match (b) { case IrUnionType(y) { return x.name == y.name; } default { return false; } }
            }
            case IrFuncPtrType(x) {
                match (b) { case IrFuncPtrType(y) { return Types.Same(a, b); } default { return false; } }
            }
            default { return false; }
        }
    }

    /*
     * IsLiteral - True for a bare constant: the one place a same-type cast is deliberate, since
     * '0x00100000 as int' pins a bit pattern's width where inference would otherwise decide it
     */
    bool func IsLiteral(IrExpr e) {
        match (e) {
            case IrLitInt(x) { return true; }
            case IrLitFloat(x) { return true; }
            case IrLitChar(x) { return true; }
            case IrLitBool(x) { return true; }
            case IrLitString(x) { return true; }
            case IrLitNull(x) { return true; }
            case IrEnumConst(x) { return true; }
            default { return false; }
        }
    }

    /*
     * ReportWrongKind - Reports a name a scope does declare, but as something else - the function
     * 'kernel.X' where a type was wanted. 
     */
    bool func ReportWrongKind(String code, String wanted, String qualified, String file, TextSpan span) {
        match (self.mangler.ScopedKind(qualified)) {
            case None { return false; }
            case Some(have) {
                if (have == wanted) { return false; }
                if (!self.wrongKind.AddNew(file + "|" + qualified)) { return true; }
                let String shown = self.mangler.DisplayName(qualified);
                let List[String] hints = new List[String]();
                hints.Add("the declaration of '" + shown + "' takes over the name in its scope, so " +
                          wanted + " of that name outside it cannot be reached from here");
                self.diag.Error(code, file, span, "'" + shown + "' is " + have + " here, not " + wanted, hints);
                return true;
            }
        }
    }

    /*
     * ReportNotVisible - Reports a name that does exist, but only inside a scope this code is not in.
     */
    bool func ReportNotVisible(String kind, String bare, String file, TextSpan span) {
        let List[String] paths = self.mangler.ScopedCandidates(bare);
        if (paths.Length() == 0) { return false; }
        if (!self.notVisible.AddNew(file + "|" + bare)) { return true; }

        let List[String] quoted = new List[String]();
        let List[String] owners = new List[String]();
        let int i = 0;
        while (i < paths.Length()) {
            let String p = paths.Get(i);
            let int dot = p.LastIndexOf(".");
            let String owner = dot > 0 ? p.Substring(0, dot) : p;
            owners.Add(owner);
            quoted.Add("'" + owner + "'");
            i = i + 1;
        }

        let List[String] hints = new List[String]();
        hints.Add(owners.Length() == 1
            ? "reference it from inside '" + owners.Get(0) + "', or move it out to the enclosing realm"
            : "reference it from inside the declaring scope, or move it out to the enclosing realm");

        self.diag.Error(Codes.ScopedNameNotVisible(), file, span,
            kind + " '" + bare + "' is declared inside " + String.Join(quoted, " and ") +
            " and is not visible here", hints);
        return true;
    }

    /*
     * AddInstantiationHint - Names the generic instantiation an error came from.
     */
    void func AddInstantiationHint(List[String] hints, String instance) {
        if (instance.Length() == 0) { return; }
        match (self.mangler.TryGetGenericInstance(instance)) {
            case None { }
            case Some(k) {
                hints.Add("this comes from the instantiation '" + self.mangler.DisplayName(instance) +
                          "'; the type arguments have to satisfy what the generic's body does with them");

                let List[String] args = GK.Args(k);
                if (!args.Contains("String")) { return; }
                let String sibling = "String" + GK.Base(k);
                if (!self.mangler.IsGenericTemplate(sibling) && !self.sym.IsClass(sibling)) { return; }

                let List[String] rest = new List[String]();
                let int i = 0;
                while (i < args.Length()) {
                    if (args.Get(i) != "String") { rest.Add(self.mangler.DisplayName(args.Get(i))); }
                    i = i + 1;
                }
                let String spelled = rest.Length() > 0
                    ? sibling + "[" + String.Join(rest, ", ") + "]"
                    : sibling;
                hints.Add("for a 'String' key, use '" + spelled + "' - it hashes the text rather " +
                          "than the reference, which is what '" + self.mangler.DisplayName(GK.Base(k)) + "' cannot do");
            }
        }
    }

    /*
     * VisOf - The IR visibility a realm maps to
     */
    Visibility func VisOf(Realm r) {
        if (r == Realm.Kernel) { return Visibility.Kernel; }
        if (r == Realm.User) { return Visibility.User; }
        return Visibility.Shared;
    }

    /*
     * WarnIfEmpty - An empty control-statement body is almost always an editing accident
     */
    void func WarnIfEmpty(IrBlock blk, String what, ResolveCtx ctx, TextSpan span) {
        if (blk.stmts.Length() == 0) {
            self.diag.Warn(Codes.EmptyBlock(), ctx.file, span, "empty '" + what + "' body");
        }
    }

    /*
     * CheckCondition - A condition must be bool.
     */
    void func CheckCondition(IrExpr c, ResolveCtx ctx, bool allowConst) {
        let IrType ty = Exprs2.TypeOf(c);
        match (ty) { case IrResultType(r) { return; } default { } }
        if (Types.IsError(ty)) { return; }

        let bool isBool = false;
        match (ty) { case IrPrimType(p) { isBool = p.cName == "bool"; } default { } }
        if (!isBool) {
            self.diag.Error(Codes.ConditionNotBool(), ctx.file, Exprs2.SpanOf(c),
                "condition must be 'bool', got '" + self.Describe(ty) + "'");
            return;
        }
        self.WarnConstCondition(c, ctx, allowConst);
    }

    /*
     * WarnConstCondition - Warns when a condition is decided before it is evaluated: a literal, or
     * a comparison of a value against itself.
     */
    void func WarnConstCondition(IrExpr c, ResolveCtx ctx, bool allowConst) {
        match (c) {
            case IrLitBool(lb) {
                if (!allowConst) {
                    let List[String] hints = new List[String]();
                    hints.Add(lb.value ? "the branch always runs" : "the branch is never taken");
                    self.diag.Warn(Codes.ConstantCondition(), ctx.file, Exprs2.SpanOf(c),
                        "this condition is always " + (lb.value ? "true" : "false"), hints);
                }
                return;
            }
            case IrBinOp(b) {
                if (self.IsComparison(b.op) && self.SameStorage(b.left, b.right)) {
                    self.WarnSelfComparison(c, ctx);
                }
                return;
            }
            default { }
        }
        if (self.IsSelfUnionComparison(c)) { self.WarnSelfComparison(c, ctx); }
    }

    /*
     * WarnSelfComparison - The shared body of the two self-comparison warnings
     */
    void func WarnSelfComparison(IrExpr c, ResolveCtx ctx) {
        let List[String] hints = new List[String]();
        hints.Add("did you mean to compare against a different value?");
        self.diag.Warn(Codes.SelfComparison(), ctx.file, Exprs2.SpanOf(c),
            "this compares a value against itself, so the result is constant", hints);
    }

    /*
     * IsComparison - True for the six relational and equality operators
     */
    bool func IsComparison(BinOp op) {
        return op == BinOp.Eq || op == BinOp.Ne || op == BinOp.Lt || op == BinOp.Le || op == BinOp.Gt || op == BinOp.Ge;
    }

    /*
     * IsSelfUnionComparison - True for a union equality, or its negation, over two operands naming the same storage.
     */
    bool func IsSelfUnionComparison(IrExpr c) {
        let IrExpr e = c;
        match (e) {
            case IrUnaryOp(neg) { if (neg.op == UnOp.Not) { e = neg.operand; } }
            default { }
        }
        match (e) {
            case IrStaticCall(call) {
                return self.IsUnionEqCall(call) && call.args.Length() == 2 &&
                       self.SameStorage(call.args.Get(0), call.args.Get(1));
            }
            default { return false; }
        }
    }

    /*
     * IsUnionEqCall - True when a static call is a union's generated structural equality: two
     * arguments of one union type, dispatched to exactly that union's '__eq'
     */
    bool func IsUnionEqCall(IrStaticCall call) {
        if (call.args.Length() != 2) { return false; }
        match (Exprs2.TypeOf(call.args.Get(0))) {
            case IrUnionType(a) {
                match (Exprs2.TypeOf(call.args.Get(1))) {
                    case IrUnionType(b) {
                        return a.name == b.name && call.cName == self.mangler.UnionEq(a.name);
                    }
                    default { return false; }
                }
            }
            default { return false; }
        }
    }

    /*
     * SameStorage - True when two expressions name the same storage, so comparing them compares a value with itself.
     */
    bool func SameStorage(IrExpr a, IrExpr b) {
        match (a) {
            case IrVar(x) {
                match (b) { case IrVar(y) { return x.name == y.name; } default { return false; } }
            }
            case IrSelfExpr(x) {
                match (b) {
                    case IrSelfExpr(y) { return x.className == y.className; }
                    default { return false; }
                }
            }
            case IrFieldLoad(x) {
                match (b) {
                    case IrFieldLoad(y) {
                        return x.field == y.field && self.SameStorage(x.obj, y.obj);
                    }
                    default { return false; }
                }
            }
            case IrDeref(x) {
                match (b) {
                    case IrDeref(y) { return self.SameStorage(x.ptr, y.ptr); }
                    default { return false; }
                }
            }
            case IrUnionField(x) {
                match (b) {
                    case IrUnionField(y) {
                        return x.field == y.field && x.variantIndex == y.variantIndex && self.SameStorage(x.target, y.target);
                    }
                    default { return false; }
                }
            }
            case IrIndex(x) {
                match (b) {
                    case IrIndex(y) {
                        if (!self.SameStorage(x.obj, y.obj)) { return false; }
                        match (x.idx) {
                            case IrLitInt(xi) {
                                match (y.idx) {
                                    case IrLitInt(yi) { return xi.value == yi.value; }
                                    default { return false; }
                                }
                            }
                            default { return false; }
                        }
                    }
                    default { return false; }
                }
            }
            default { return false; }
        }
    }

    /*
     * CheckLValue - An assignment target must name storage
     */
    void func CheckLValue(IrExpr target, ResolveCtx ctx) {
        match (target) {
            case IrVar(x) { return; }
            case IrGlobal(x) { return; }
            case IrFieldLoad(x) { return; }
            case IrIndex(x) { return; }
            case IrDeref(x) { return; }
            default { }
        }
        self.diag.Error(Codes.NotAnLvalue(), ctx.file, Exprs2.SpanOf(target),
            "assignment target must be a variable, field, or element");
    }

    /*
     * CheckCompound - Both operands of a compound assignment.
     */
    void func CheckCompound(AssignOp op, IrExpr target, IrExpr value, ResolveCtx ctx) {
        if (Types.IsError(Exprs2.TypeOf(target)) || Types.IsError(Exprs2.TypeOf(value))) { return; }
        let bool bitwise = Ops.IsBitwise(op);
        let bool okTarget = bitwise ? self.IsInteger(Exprs2.TypeOf(target)) : self.IsArith(Exprs2.TypeOf(target));
        let bool okValue = bitwise ? self.IsInteger(Exprs2.TypeOf(value)) : self.IsArith(Exprs2.TypeOf(value));
        if (!okTarget) {
            self.diag.Error(Codes.TypeMismatch(), ctx.file, Exprs2.SpanOf(target),
                "operator '" + Ops.AssignSym(op) + "' cannot be applied to '" +
                self.Describe(Exprs2.TypeOf(target)) + "'");
        } else if (!okValue) {
            self.diag.Error(Codes.TypeMismatch(), ctx.file, Exprs2.SpanOf(value),
                "operator '" + Ops.AssignSym(op) + "' requires a" +
                (bitwise ? "n integer" : " numeric") + " right-hand side, got '" +
                self.Describe(Exprs2.TypeOf(value)) + "'");
        }
    }

    /*
     * FindAsOperator - The destination class's 'as' operator whose parameter matches the source type.
     */
    Optional[Symbol] func FindAsOperator(String destCls, IrType from) {
        let List[Symbol] ops = self.sym.OperatorOverloads(destCls, "as");
        let int i = 0;
        while (i < ops.Length()) {
            let Symbol op = ops.Get(i);
            match (op.sig) {
                case Some(g) {
                    if (g.params.Length() == 1 &&
                        Types.Same(self.ResolveTypeSpec(g.params.Get(0).type), from) &&
                        Types.Same(self.ResolveType(g.returnType), self.t.ClassRef(destCls))) {
                        return Optional.Some(op);
                    }
                }
                case None { }
            }
            i = i + 1;
        }
        return Optional[Symbol].None();
    }

    /*
     * CheckCast - Validates an explicit cast: numeric, enum-to-integer, or pointer inside unsafe.
     */
    void func CheckCast(IrExpr value, IrType to, ResolveCtx ctx) {
        let IrType from = Exprs2.TypeOf(value);

        if (Types.Same(from, to)) {
            if (!Types.IsVoid(from) && !self.IsLiteral(value)) {
                let List[String] hints = new List[String]();
                hints.Add("remove the cast");
                self.diag.Warn(Codes.RedundantCast(), ctx.file, Exprs2.SpanOf(value),
                    "this cast is redundant: the value is already '" + self.Describe(to) + "'", hints);
            }
            return;
        }

        match (value) {
            case IrLitNull(n) {
                match (to) {
                    case IrClassRef(c) { return; }
                    case IrPtrType(p) { return; }
                    default { }
                }
            }
            default { }
        }

        if (Types.IsError(from) || Types.IsError(to)) { return; }
        if (Types.IsVoid(from) || Types.IsVoid(to)) { self.RejectCast(value, from, to, ctx); return; }

        if (self.IsNum(from) && self.IsNum(to)) { return; }
        if (self.IsEnumIntCast(from, to)) { return; }

        if (self.IsPointerCast(from, to)) {
            if (!ctx.inUnsafe) {
                self.diag.Error(Codes.UnsafeRequired(), ctx.file, Exprs2.SpanOf(value), "pointer cast requires an 'unsafe' block");
            }
            return;
        }
        self.RejectCast(value, from, to, ctx);
    }

    /*
     * IsEnumIntCast - True for enum-to-integer or integer-to-enum, the two directions that need no
     * conversion beyond a reinterpretation
     */
    bool func IsEnumIntCast(IrType from, IrType to) {
        match (from) { case IrEnumType(e) { if (self.IsInteger(to)) { return true; } } default { } }
        match (to) { case IrEnumType(e) { if (self.IsInteger(from)) { return true; } } default { } }
        return false;
    }

    /*
     * IsPointerCast - True when either side is a pointer and both sides are a pointer or a
     * primitive, which is the shape that needs unsafe
     */
    bool func IsPointerCast(IrType from, IrType to) {
        let bool eitherPtr = false;
        match (from) { case IrPtrType(p) { eitherPtr = true; } default { } }
        match (to) { case IrPtrType(p) { eitherPtr = true; } default { } }
        return eitherPtr && self.IsPtrOrPrim(from) && self.IsPtrOrPrim(to);
    }

    /*
     * IsPtrOrPrim - True for a pointer or a primitive
     */
    bool func IsPtrOrPrim(IrType ty) {
        match (ty) {
            case IrPtrType(p) { return true; }
            case IrPrimType(p) { return true; }
            default { return false; }
        }
    }

    /*
     * RejectCast - The invalid-cast diagnostic, with the hint that names the fix when someone
     * tried to cast a class out to a primitive
     */
    void func RejectCast(IrExpr value, IrType from, IrType to, ResolveCtx ctx) {
        let List[String] hints = new List[String]();
        let bool classOut = false;
        match (from) {
            case IrClassRef(c) {
                match (to) {
                    case IrPrimType(p) { classOut = true; }
                    case IrEnumType(e) { classOut = true; }
                    default { }
                }
            }
            default { }
        }
        if (classOut) {
            hints.Add("'as' only converts INTO a class, never out of one to a primitive - add a " +
                      "named conversion method on '" + self.Describe(from) + "' instead, e.g. '" +
                      self.Describe(to) + " func ToSomething()'");
        }
        self.AddInstantiationHint(hints, self.InstanceOrClass(ctx));
        self.diag.Error(Codes.InvalidCast(), ctx.file, Exprs2.SpanOf(value),
            "cannot cast '" + self.Describe(from) + "' to '" + self.Describe(to) + "'", hints);
    }

    // TODO: resolve expressions, CoerceArgs, statements, top-level decls, and safety walks
}
