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

    /*
     * WarnIfLooksInterpolated - Warns when a plain string contains '{name}' and 'name' is a
     * variable actually in scope.
     */
    void func WarnIfLooksInterpolated(StrLitExpr sl, ResolveCtx ctx) {
        let String raw = sl.value;
        let int i = 0;
        while (i < raw.Length()) {
            if (raw.CharAt(i) != '{') { i = i + 1; continue; }
            let int close = raw.IndexOf("}", i + 1);
            if (close < 0) { return; }
            let String inner = raw.Substring(i + 1, close - i - 1);
            i = close;
            if (inner.Length() == 0) { continue; }
            if (!(Char.IsLetter(inner.CharAt(0)) || inner.CharAt(0) == '_')) { continue; }

            let bool ident = true;
            let int j = 1;
            while (j < inner.Length() && ident) {
                ident = Char.IsLetterOrDigit(inner.CharAt(j)) || inner.CharAt(j) == '_';
                j = j + 1;
            }
            if (!ident) { continue; }
            if (IsNone(ctx.locals.Lookup(inner))) { continue; }

            let List[String] hints = new List[String]();
            hints.Add("write $\"...\" to substitute the value, or escape the brace if the text is literal");
            self.diag.Warn(Codes.MissingInterpolation(), ctx.file, sl.span,
                "this string contains '{" + inner + "}' and '" + inner +
                "' is a variable in scope, but the string is not interpolated", hints);
            return;
        }
    }

    /*
     * ReturnsList - True when at least one statement in a list definitely returns
     */
    bool func ReturnsList(List[IrStmt] stmts) {
        let int i = 0;
        while (i < stmts.Length()) {
            if (self.DefinitelyReturns(stmts.Get(i))) { return true; }
            i = i + 1;
        }
        return false;
    }

    /*
     * DefinitelyReturns - True when a statement returns or throws on EVERY path.
     */
    bool func DefinitelyReturns(IrStmt s) {
        match (s) {
            case IrReturn(x) { return true; }
            case IrThrow(x) { return true; }
            case IrPanic(x) { return true; }
            case IrBlock(b) { return self.ReturnsList(b.stmts); }
            case IrUnsafeBlock(u) { return self.ReturnsList(u.body.stmts); }
            case IrIf(i) {
                match (i.otherwise) {
                    case None { return false; }
                    case Some(e) {
                        return self.DefinitelyReturns(IrStmt.IrBlock(i.then)) && self.DefinitelyReturns(IrStmt.IrBlock(e));
                    }
                }
            }
            case IrWhile(w) {
                return self.IsTrueLit(w.cond) && !self.HasLoopBreak(IrStmt.IrBlock(w.body));
            }
            case IrFor(f) {
                let bool always = false;
                match (f.cond) {
                    case None { always = true; }
                    case Some(c) { always = self.IsTrueLit(c); }
                }
                return always && !self.HasLoopBreak(IrStmt.IrBlock(f.body));
            }
            case IrTryCatch(t) {
                return self.DefinitelyReturns(IrStmt.IrBlock(t.tryBlock)) && self.DefinitelyReturns(IrStmt.IrBlock(t.catchBlock));
            }
            case IrSwitch(sw) {
                match (sw.otherwise) {
                    case None { return false; }
                    case Some(d) {
                        let int i = 0;
                        while (i < sw.cases.Length()) {
                            if (!self.DefinitelyReturns(IrStmt.IrBlock(sw.cases.Get(i).body))) {
                                return false;
                            }
                            i = i + 1;
                        }
                        return self.DefinitelyReturns(IrStmt.IrBlock(d));
                    }
                }
            }
            case IrMatch(ms) {
                let int i = 0;
                while (i < ms.cases.Length()) {
                    if (!self.DefinitelyReturns(IrStmt.IrBlock(ms.cases.Get(i).body))) { return false; }
                    i = i + 1;
                }
                match (ms.otherwise) {
                    case None { return true; }
                    case Some(d) { return self.DefinitelyReturns(IrStmt.IrBlock(d)); }
                }
            }
            default { return false; }
        }
    }

    /*
     * IsTrueLit - True for the literal 'true', the condition that makes a loop unexitable
     */
    bool func IsTrueLit(IrExpr e) {
        match (e) { case IrLitBool(b) { return b.value; } default { return false; } }
    }

    /*
     * HasLoopBreak - True when a statement contains a 'break' that would exit the ENCLOSING loop.
     * Does not descend into a nested loop, whose breaks target that one instead.
     */
    bool func HasLoopBreak(IrStmt s) {
        match (s) {
            case IrBreak(x) { return true; }
            case IrBlock(b) {
                let int i = 0;
                while (i < b.stmts.Length()) {
                    if (self.HasLoopBreak(b.stmts.Get(i))) { return true; }
                    i = i + 1;
                }
                return false;
            }
            case IrUnsafeBlock(u) { return self.HasLoopBreak(IrStmt.IrBlock(u.body)); }
            case IrDeclVar(d) {
                match (d.init) {
                    case Some(e) { return self.HasHandlerBreak(e); }
                    case None { return false; }
                }
            }
            case IrAssign(a) { return self.HasHandlerBreak(a.value); }
            case IrExprStmt(e) { return self.HasHandlerBreak(e.expr); }
            case IrIf(i) {
                if (self.HasLoopBreak(IrStmt.IrBlock(i.then))) { return true; }
                match (i.otherwise) {
                    case Some(e) { return self.HasLoopBreak(IrStmt.IrBlock(e)); }
                    case None { return false; }
                }
            }
            case IrTryCatch(t) {
                return self.HasLoopBreak(IrStmt.IrBlock(t.tryBlock)) || self.HasLoopBreak(IrStmt.IrBlock(t.catchBlock));
            }
            case IrSwitch(sw) {
                let int i = 0;
                while (i < sw.cases.Length()) {
                    if (self.HasLoopBreak(IrStmt.IrBlock(sw.cases.Get(i).body))) { return true; }
                    i = i + 1;
                }
                match (sw.otherwise) {
                    case Some(d) { return self.HasLoopBreak(IrStmt.IrBlock(d)); }
                    case None { return false; }
                }
            }
            case IrMatch(m) {
                let int i = 0;
                while (i < m.cases.Length()) {
                    if (self.HasLoopBreak(IrStmt.IrBlock(m.cases.Get(i).body))) { return true; }
                    i = i + 1;
                }
                match (m.otherwise) {
                    case Some(d) { return self.HasLoopBreak(IrStmt.IrBlock(d)); }
                    case None { return false; }
                }
            }
            default { return false; }
        }
    }

    /*
     * HasHandlerBreak - True when a root-position expression carries a catch handler containing a break.
     */
    bool func HasHandlerBreak(IrExpr e) {
        match (e) {
            case IrCatchCall(cc) { return self.HasLoopBreak(IrStmt.IrBlock(cc.handler)); }
            default { return false; }
        }
    }

    /*
     * CheckThrowsReturn - Rejects a 'throws' return type with no valid Result_T spelling.
     */
    void func CheckThrowsReturn(IrType ret, bool isThrows, String display, ResolveCtx ctx, TextSpan span) {
        if (!isThrows) { return; }
        let bool bad = false;
        match (ret) {
            case IrPtrType(p) { bad = true; }
            case IrArrayType(a) { bad = true; }
            case IrFuncPtrType(f) { bad = true; }
            default { }
        }
        if (bad) {
            self.diag.Error(Codes.BadThrowsReturnType(), ctx.file, span,
                "'" + display + "': a 'throws' function cannot return '" + self.Describe(ret) +
                "'; supported 'throws' return types are void, primitives, enums, unions, String, and classes");
        }
    }

    /*
     * CheckMissingReturn - Reports a non-void function that doesn't return on every path
     */
    void func CheckMissingReturn(Optional[IrBlock] body, IrType ret, bool isThrows, TextSpan span, String display, ResolveCtx ctx) {
        match (body) {
            case None { return; }
            case Some(b) {
                if (isThrows) { return; }
                if (Types.IsVoid(ret)) { return; }
                match (ret) { case IrResultType(r) { return; } default { } }
                if (self.ReturnsList(b.stmts)) { return; }

                let List[String] hints = new List[String]();
                if (self.HasNativeStmt(b.stmts)) {
                    hints.Add("a 'native { }' block is raw C, so a 'return' inside one is not " + "visible to this check");
                    hints.Add("either make the whole body native - put 'native' after the signature " +
                              "instead of inside the braces - or have the native block store its " + "result in a local and return that local");
                }
                self.diag.Error(Codes.MissingReturn(), ctx.file, span,
                    "'" + display + "' must return '" + self.Describe(ret) + "' on every path", hints);
            }
        }
    }

    /*
     * HasNativeStmt - True when a native block appears anywhere in a statement list. Walked with
     * IrWalk so a newly added statement kind cannot quietly hide one.
     */
    bool func HasNativeStmt(List[IrStmt] stmts) {
        let FoundFlag f = new FoundFlag();
        let IrWalk[FoundFlag] w = new IrWalk[FoundFlag](f, FindNativeStmt, null);
        let int i = 0;
        while (i < stmts.Length()) { w.WalkStmt(stmts.Get(i)); i = i + 1; }
        return f.found;
    }

    /*
     * CheckBodyQuality - The warnings that are about a body as a whole instead of any one
     * statement: a redundant trailing return, an unread local, an unread parameter, and a read
     * before assignment.
     */
    void func CheckBodyQuality(IrBlock body, IrType ret, TextSpan span, ResolveCtx ctx, List[Param] pars, TextSpan parSpan) {
        if (Types.IsVoid(ret) && body.stmts.Length() > 0) {
            match (body.stmts.Get(body.stmts.Length() - 1)) {
                case IrReturn(r) {
                    if (IsNone(r.value)) {
                        self.diag.Warn(Codes.RedundantReturn(), ctx.file, span, "redundant trailing 'return;'");
                    }
                }
                default { }
            }
        }

        let BodyQuality q = new BodyQuality();
        let IrWalk[BodyQuality] w = new IrWalk[BodyQuality](q, BodyQualityStmt, BodyQualityExpr);
        w.WalkStmt(IrStmt.IrBlock(body));

        if (q.native) { return; }
        self.CheckDefiniteAssignment(body, ctx);

        let StringSet seen = new StringSet();
        let int i = 0;
        while (i < q.declNames.Length()) {
            let String name = q.declNames.Get(i);
            if (seen.AddNew(name) && !DeliberatelyUnused(name) && !q.used.Has(name)) {
                self.diag.Warn(Codes.UnusedVariable(), ctx.file, q.declSpans.Get(i), "unused variable '" + name + "'");
            }
            i = i + 1;
        }

        let int j = 0;
        while (j < pars.Length()) {
            let Param p = pars.Get(j);
            j = j + 1;
            if (DeliberatelyUnused(p.name)) { continue; }
            if (q.used.Has(p.name) || seen.Has(p.name)) { continue; }
            let List[String] hints = new List[String]();
            hints.Add("remove it, or prefix the name with '_' if it is deliberately ignored");
            self.diag.Warn(Codes.UnusedParameter(), ctx.file,
                TS.IsNone(p.span) ? parSpan : p.span, "unused parameter '" + p.name + "'", hints);
        }
    }

    /*
     * CheckMemberAccess - Reports a private member reached from outside its declaring class
     */
    void func CheckMemberAccess(String owner, String member, ResolveCtx ctx, TextSpan span) {
        if (self.sym.IsPrivateMember(owner, member) && ctx.curClass != owner) {
            let String shown = self.mangler.DisplayName(owner);
            self.diag.Error(Codes.PrivateMember(), ctx.file, span,
                "'" + shown + "." + member + "' is private and cannot be accessed from outside '" + shown + "'");
        }
    }

    /*
     * CheckOperatorAccess - The same, for an operator overload
     */
    void func CheckOperatorAccess(String owner, String op, ResolveCtx ctx, TextSpan span) {
        if (self.sym.IsPrivateMember(owner, "operator " + op) && ctx.curClass != owner) {
            let String shown = self.mangler.DisplayName(owner);
            self.diag.Error(Codes.PrivateMember(), ctx.file, span,
                "operator '" + op + "' on '" + shown + "' is private and cannot be used from outside '" + shown + "'");
        }
    }

    /*
     * CheckThrowsHandled - A call that can fail must be somewhere the failure goes: inside a try,
     * inside another throws function, or under its own inline catch
     */
    void func CheckThrowsHandled(ResolveCtx ctx, TextSpan span) {
        if (!ctx.inTry && !ctx.inThrowsFunc && !ctx.catchWrapped) {
            let List[String] hints = new List[String]();
            hints.Add("or handle it in place: 'let T x = f() catch { assign <fallback>; };'");
            self.diag.Error(Codes.ThrowsOutsideTry(), ctx.file, span,
                "throwing call must be inside a 'try' block or a 'throws' function", hints);
        }
    }

    /*
     * AssignsOrExitsList - True when at least one statement in a list ends the handler
     */
    bool func AssignsOrExitsList(List[IrStmt] stmts) {
        let int i = 0;
        while (i < stmts.Length()) {
            if (self.AssignsOrExits(stmts.Get(i))) { return true; }
            i = i + 1;
        }
        return false;
    }

    /*
     * AssignsOrExits - True when a statement definitely ends its enclosing catch handler, either
     * by supplying a value with 'assign' or by transferring control out of it entirely
     */
    bool func AssignsOrExits(IrStmt s) {
        match (s) {
            case IrAssignValue(x) { return true; }
            case IrBreak(x) { return true; }
            case IrContinue(x) { return true; }
            case IrBlock(b) { return self.AssignsOrExitsList(b.stmts); }
            case IrUnsafeBlock(u) { return self.AssignsOrExitsList(u.body.stmts); }
            case IrIf(i) {
                match (i.otherwise) {
                    case None { return false; }
                    case Some(e) {
                        return self.AssignsOrExits(IrStmt.IrBlock(i.then)) && self.AssignsOrExits(IrStmt.IrBlock(e));
                    }
                }
            }
            case IrTryCatch(t) {
                return self.AssignsOrExits(IrStmt.IrBlock(t.tryBlock)) && self.AssignsOrExits(IrStmt.IrBlock(t.catchBlock));
            }
            case IrSwitch(sw) {
                match (sw.otherwise) {
                    case None { return false; }
                    case Some(d) {
                        let int i = 0;
                        while (i < sw.cases.Length()) {
                            if (!self.AssignsOrExits(IrStmt.IrBlock(sw.cases.Get(i).body))) { return false; }
                            i = i + 1;
                        }
                        return self.AssignsOrExits(IrStmt.IrBlock(d));
                    }
                }
            }
            case IrMatch(ms) {
                let int i = 0;
                while (i < ms.cases.Length()) {
                    if (!self.AssignsOrExits(IrStmt.IrBlock(ms.cases.Get(i).body))) { return false; }
                    i = i + 1;
                }
                match (ms.otherwise) {
                    case None { return true; }
                    case Some(d) { return self.AssignsOrExits(IrStmt.IrBlock(d)); }
                }
            }
            default { return self.DefinitelyReturns(s); }
        }
    }

    /*
     * ContainsAssignValue - True when an 'assign' appears anywhere inside a statement. We use this to
     * reject one in a handler that has no declaration to assign to.
     */
    bool func ContainsAssignValue(IrStmt s) {
        let ContainsFlag c = new ContainsFlag();
        let IrWalk[ContainsFlag] w = new IrWalk[ContainsFlag](c, FindAssignValue, null);
        w.WalkStmt(s);
        return c.found;
    }

    /*
     * CheckThrowsPlacement - The whole-body backstop for throws placement.
     */
    void func CheckThrowsPlacement(IrBlock body, ResolveCtx ctx) {
        let ThrowsPlacement st = new ThrowsPlacement(self, ctx.file);
        st.Check(body);
    }

    /*
     * CatchNotAtRoot - Spelled once because two sites report it
     */
    public String func CatchNotAtRoot() {
        return "a 'catch' handler must cover a whole declaration or assignment, not a call nested " +
               "inside a larger expression";
    }

    /*
     * CatchNotAtRootHints - The hints that go with it
     */
    public List[String] func CatchNotAtRootHints() {
        let List[String] h = new List[String]();
        h.Add("a handler supplies the value for one target, so it can only sit at one: " +
              "'let T x = f() catch { ... };' or 'x = f() catch { ... };'");
        h.Add("bind the call to its own local first, then use that local here");
        return h;
    }

    /*
     * ForbidNestedThrows - Reports a throwing call nested inside a larger expression.
     */
    void func ForbidNestedThrows(IrExpr e, ResolveCtx ctx, bool allowRoot) {
        if (!allowRoot) {
            match (e) {
                case IrThrowsCall(tc) {
                    self.diag.Error(Codes.ThrowsOutsideTry(), ctx.file, Exprs2.SpanOf(e),
                        "throwing call cannot appear inside a larger expression");
                }
                case IrThrowsInstanceCall(ti) {
                    self.diag.Error(Codes.ThrowsOutsideTry(), ctx.file, Exprs2.SpanOf(e),
                        "throwing call cannot appear inside a larger expression");
                }
                default { }
            }
        }

        match (e) {
            case IrCatchCall(cc) {
                if (!allowRoot) {
                    self.ReportPlacementOnce(Exprs2.SpanOf(e), self.CatchNotAtRoot(), self.CatchNotAtRootHints(), ctx);
                } else {
                    self.ForbidNestedThrows(cc.call, ctx, true);
                }
                return;
            }
            default { }
        }

        let List[IrExpr] kids = ChildExprs(e);
        let int i = 0;
        while (i < kids.Length()) { self.ForbidNestedThrows(kids.Get(i), ctx, false); i = i + 1; }
    }

    /*
     * ForbidNestedThrowsOpt - ForbidNestedThrows over a value that may be absent
     */
    void func ForbidNestedThrowsOpt(Optional[IrExpr] e, ResolveCtx ctx, bool allowRoot) {
        match (e) { case Some(x) { self.ForbidNestedThrows(x, ctx, allowRoot); } case None { } }
    }

    /*
     * CheckRootThrowsValue - Checks a value in a position that MAY hold a throwing call: a
     * declaration initializer, or an assignment right-hand side.
     */
    IrExpr func CheckRootThrowsValue(IrExpr value, IrType targetType, String what, ResolveCtx ctx, TextSpan span) {
        self.ForbidNestedThrows(value, ctx, true);

        match (value) {
            case IrCatchCall(cc) {
                if (!self.AssignsOrExits(IrStmt.IrBlock(cc.handler))) {
                    let List[String] hints = new List[String]();
                    hints.Add("end every path with 'assign <value>;'");
                    hints.Add("or leave the handler through 'return', 'throw', 'break', or 'continue'");
                    self.diag.Error(Codes.CatchHandlerNoAssign(), ctx.file, cc.handler.span,
                        "this 'catch' handler can finish without supplying a value for " + what, hints);
                }
            }
            default { }
        }

        match (Exprs2.TypeOf(value)) {
            case IrResultType(rt) {
                let IrExpr probe = IrExpr.IrVar(new IrVar("_v", rt.inner, false));
                if (!self.Assignable(probe, targetType)) {
                    self.diag.Error(Codes.TypeMismatch(), ctx.file, span,
                        "this throwing call produces '" + self.Describe(rt.inner) +
                        "', which cannot be assigned to " + what + " of type '" +
                        self.Describe(targetType) + "'");
                }
                return value;
            }
            default { }
        }

        let IrExpr coerced = self.Coerce(value, targetType, ctx);
        self.CheckAssign(coerced, targetType, what, ctx, Codes.TypeMismatch());
        return coerced;
    }

    /*
     * ReportPlacementOnce - Reports a misplaced throwing call unless something already complained
     * about the same span, so a form-specific message and the general one never both fire
     */
    void func ReportPlacementOnce(TextSpan span, String message, List[String] hints, ResolveCtx ctx) {
        if (self.AlreadyReportedThrowsAt(span)) { return; }
        self.diag.Error(Codes.ThrowsOutsideTry(), ctx.file, span, message, hints);
    }

    /*
     * AlreadyReportedThrowsAt - True when a throws-placement diagnostic already sits at this span
     */
    public bool func AlreadyReportedThrowsAt(TextSpan span) {
        let List[Diagnostic] all = self.diag.All();
        let int i = 0;
        while (i < all.Length()) {
            let Diagnostic d = all.Get(i);
            if (Diags.Code(d) == Codes.ThrowsOutsideTry() &&
                SameSpan(Locs.Span(Diags.Loc(d)), span)) {
                return true;
            }
            i = i + 1;
        }
        return false;
    }

    /*
     * ForbidThrowsInAssignForm - Rejects a throwing call in an assignment form with nowhere to put the result.
     */
    void func ForbidThrowsInAssignForm(IrExpr value, String form, ResolveCtx ctx) {
        let bool throwing = false;
        match (value) {
            case IrCatchCall(x) { throwing = true; }
            case IrThrowsCall(x) { throwing = true; }
            case IrThrowsInstanceCall(x) { throwing = true; }
            default { }
        }
        if (!throwing) { return; }
        let List[String] hints = new List[String]();
        hints.Add("bind it first: 'let T tmp = f() catch { assign <fallback>; };', then use 'tmp' here");
        self.diag.Error(Codes.ThrowsOutsideTry(), ctx.file, Exprs2.SpanOf(value),
            "a throwing call cannot be the value of " + form, hints);
    }

    /*
     * IsPure - True when an expression is side-effect free, so it may be re-emitted or dropped
     */
    bool func IsPure(IrExpr e) {
        match (e) {
            case IrLitInt(x) { return true; }
            case IrLitChar(x) { return true; }
            case IrLitFloat(x) { return true; }
            case IrLitBool(x) { return true; }
            case IrLitString(x) { return true; }
            case IrLitNull(x) { return true; }
            case IrEnumConst(x) { return true; }
            case IrVar(x) { return true; }
            case IrSelfExpr(x) { return true; }
            case IrFuncRef(x) { return true; }
            case IrSizeof(x) { return true; }
            case IrDefault(x) { return true; }
            case IrFieldLoad(fl) { return self.IsPure(fl.obj); }
            case IrIndex(ix) { return self.IsPure(ix.obj) && self.IsPure(ix.idx); }
            case IrUnionField(uf) { return self.IsPure(uf.target); }
            case IrUnaryOp(u) { return self.IsPure(u.operand); }
            case IrBinOp(b) { return self.IsPure(b.left) && self.IsPure(b.right); }
            case IrCast(c) { return self.IsPure(c.value); }
            case IrAddrOf(a) { return self.IsPure(a.target); }
            case IrDeref(d) { return self.IsPure(d.ptr); }
            case IrStaticCall(sc) {
                if (!self.IsUnionEqCall(sc)) { return false; }
                let int i = 0;
                while (i < sc.args.Length()) {
                    if (!self.IsPure(sc.args.Get(i))) { return false; }
                    i = i + 1;
                }
                return true;
            }
            default { return false; }
        }
    }

    /*
     * WarnIfNoEffect - Warns when an expression is computed as a statement and its value dropped.
     */
    void func WarnIfNoEffect(Expr src, IrExpr e, ResolveCtx ctx) {
        match (src) {
            case CallExpr(x) { return; }
            case NewExpr(x) { return; }
            default { }
        }
        if (!self.IsPure(e)) { return; }

        let bool isComparison = false;
        match (e) {
            case IrBinOp(b) { isComparison = b.op == BinOp.Eq || b.op == BinOp.Ne; }
            case IrStaticCall(sc) { isComparison = self.IsUnionEqCall(sc); }
            case IrUnaryOp(u) {
                if (u.op == UnOp.Not) {
                    match (u.operand) {
                        case IrStaticCall(sc2) { isComparison = self.IsUnionEqCall(sc2); }
                        default { }
                    }
                }
            }
            default { }
        }

        let List[String] hints = new List[String]();
        hints.Add(isComparison ? "'==' compares two values; use '=' to assign" : "remove it, or use its result");
        self.diag.Warn(Codes.NoEffect(), ctx.file, Exprs2.SpanOf(e),
            "this expression is computed as a statement but its value is never used", hints);
    }

    /*
     * RejectDiscardedRetain - Rejects a call to the retain intrinsic whose result is thrown away.
     */
    void func RejectDiscardedRetain(Expr src, ResolveCtx ctx) {
        match (src) {
            case CallExpr(ce) {
                match (ce.callee) {
                    case IdentExpr(id) {
                        let Optional[Symbol] fsym = self.LookupFreeFuncVisible(id.name);
                        if (!self.FuncInScope(fsym)) { return; }
                        match (fsym) {
                            case None { return; }
                            case Some(f) {
                                match (self.sym.IntrinsicOrNull(Roles.Retain())) {
                                    case None { return; }
                                    case Some(rn) { if (f.cName != rn) { return; } }
                                }
                            }
                        }
                        let List[String] hints = new List[String]();
                        hints.Add("as a statement it does nothing: the count is added to a temporary " +
                                  "that this scope releases again");
                        hints.Add("store it where something owns it: 'self.data[i] = " + id.name + "(v);'");
                        hints.Add("or hand it on: 'unsafe { return " + id.name + "(self.data[i]); }'");
                        hints.Add("keeping an object alive in storage reference counting cannot see - " +
                                  "a raw slot in a native block - means counting it in the native body " +
                                  "that stores the pointer");
                        self.diag.Error(Codes.DiscardedRetain(), ctx.file, Exprs.Span(src),
                            "'" + id.name + "' returns the reference it counted, and this call discards it",
                            hints);
                    }
                    default { }
                }
            }
            default { }
        }
    }

    /*
     * CheckDefiniteAssignment - Reports a local read before anything can have been stored into it
     */
    void func CheckDefiniteAssignment(IrBlock body, ResolveCtx ctx) {
        let DefiniteAssignment pass = new DefiniteAssignment();
        pass.Run(body);
        let int i = 0;
        while (i < pass.foundNames.Length()) {
            let String name = pass.foundNames.Get(i);
            let List[String] hints = new List[String]();
            hints.Add("a 'let' with no initialiser leaves the variable holding whatever was already there");
            hints.Add("give it a value at the declaration - 'let T " + name + " = ...;' - or assign " +
                      "it on every path that reaches this read");
            self.diag.Error(Codes.UseBeforeAssignment(), ctx.file, pass.foundSpans.Get(i),
                "'" + name + "' is read before it is assigned", hints);
            i = i + 1;
        }
    }

    /*
     * HoistIfImpure - An expression unchanged when it is pure, or bound to a fresh temporary and
     * replaced by a reference to it. Used where lowering has to evaluate something twice.
     */
    IrExpr func HoistIfImpure(IrExpr e, String prefix, List[IrStmt] stmts) {
        if (self.IsPure(e)) { return e; }
        let String name = self.Tmp(prefix);
        let IrType ty = Exprs2.TypeOf(e);
        stmts.Add(IrStmt.IrDeclVar(new IrDeclVar(name, ty, Optional.Some(e))));
        return IrExpr.IrVar(new IrVar(name, ty, false));
    }

    /*
     * Seq - A statement list collapsed to one statement, avoiding a nested block when lowering
     * produced only a single statement
     */
    IrStmt func Seq(List[IrStmt] stmts, TextSpan span) {
        if (stmts.Length() == 1) { return stmts.Get(0); }
        let IrBlock b = new IrBlock(stmts);
        b.span = span;
        return IrStmt.IrBlock(b);
    }

    /*
     * UnifyTernary - The common type of two ternary arms, or None when they can't be unified.
     */
    Optional[IrType] func UnifyTernary(IrExpr a, IrExpr b) {
        let bool aNull = false;
        let bool bNull = false;
        match (a) { case IrLitNull(x) { aNull = true; } default { } }
        match (b) { case IrLitNull(x) { bNull = true; } default { } }

        if (aNull && bNull) { return Optional[IrType].None(); }
        if (aNull) { return self.NullPartner(Exprs2.TypeOf(b)); }
        if (bNull) { return self.NullPartner(Exprs2.TypeOf(a)); }

        let IrType ta = Exprs2.TypeOf(a);
        let IrType tb = Exprs2.TypeOf(b);
        if (Types.Same(ta, tb)) { return Optional.Some(ta); }
        if (self.IsNum(ta) && self.IsNum(tb)) {
            return Optional.Some(self.NumRank(ta) >= self.NumRank(tb) ? ta : tb);
        }
        if (Types.IsString(ta) && Types.IsString(tb)) { return Optional.Some(self.t.Str()); }

        match (ta) {
            case IrPtrType(ap) {
                match (tb) {
                    case IrPtrType(bp) {
                        if (Types.Same(ap.inner, bp.inner)) { return Optional.Some(ta); }
                        if (Types.IsVoid(ap.inner)) { return Optional.Some(ta); }
                        if (Types.IsVoid(bp.inner)) { return Optional.Some(tb); }
                        return Optional[IrType].None();
                    }
                    default { return Optional[IrType].None(); }
                }
            }
            default { return Optional[IrType].None(); }
        }
    }

    /*
     * NullPartner - The type a 'null' arm takes from the other arm, when that arm can hold null
     */
    Optional[IrType] func NullPartner(IrType other) {
        match (other) {
            case IrClassRef(c) { return Optional.Some(other); }
            case IrPtrType(p) { return Optional.Some(other); }
            default { return Optional[IrType].None(); }
        }
    }

    /*
     * CoerceTo - Adapts an expression to a unified type: retypes a null literal, widens a narrower
     * numeric with an explicit cast so the arithmetic happens in the type Gata says
     */
    IrExpr func CoerceTo(IrExpr e, IrType ty) {
        match (e) {
            case IrLitNull(n) {
                let IrLitNull ln = new IrLitNull(ty);
                ln.span = Exprs2.SpanOf(e);
                return IrExpr.IrLitNull(ln);
            }
            default { }
        }
        if (Types.Same(Exprs2.TypeOf(e), ty)) { return e; }
        if (self.IsNum(Exprs2.TypeOf(e)) && self.IsNum(ty)) {
            let IrCast c = new IrCast(ty, e);
            c.span = Exprs2.SpanOf(e);
            return IrExpr.IrCast(c);
        }
        return e;
    }

    /*
     * Coerce - Adapts a value to the type it is being stored in.
     */
    IrExpr func Coerce(IrExpr e, IrType expected, ResolveCtx ctx) {
        match (expected) {
            case IrArrayType(at) {
                match (e) {
                    case IrArrayLit(lit) {
                        if (lit.elems.Length() != at.size) { return e; }
                        let List[IrExpr] coerced = new List[IrExpr]();
                        let int i = 0;
                        while (i < lit.elems.Length()) {
                            coerced.Add(self.Coerce(lit.elems.Get(i), at.elem, ctx));
                            i = i + 1;
                        }
                        let IrArrayLit out = new IrArrayLit(self.Arr(at.elem, at.size), coerced);
                        out.span = Exprs2.SpanOf(e);
                        return IrExpr.IrArrayLit(out);
                    }
                    default { return e; }
                }
            }
            default { return e; }
        }
    }

    /*
     * InType - An expression evaluated in a given type.
     */
    IrExpr func InType(IrExpr e, IrType ty) {
        if (Types.Same(Exprs2.TypeOf(e), ty)) { return e; }
        let IrCast c = new IrCast(ty, e);
        c.span = Exprs2.SpanOf(e);
        return IrExpr.IrCast(c);
    }

    /*
     * Intrinsic - The C name bound to a role, or a diagnostic naming the role nothing bound.
     */
    String func Intrinsic(String role, ResolveCtx ctx, TextSpan span) {
        match (self.sym.IntrinsicOrNull(role)) {
            case Some(n) { return n; }
            case None {
                let List[String] hints = new List[String]();
                hints.Add("the binding lives in libgata; import the module that provides it, or " +
                          "update libgata if this compiler is newer than it");
                self.diag.Error(Codes.MissingIntrinsic(), ctx.file, span,
                    "nothing in the build binds @intrinsic(" + role + "), which this expression needs",
                    hints);
                return "appa_MISSING_" + role;
            }
        }
    }

    /*
     * StaticCallAt - A static call carrying a span, the shape stringification builds repeatedly
     */
    IrExpr func StaticCallAt(String cName, IrType ty, List[IrExpr] args, TextSpan span) {
        let IrStaticCall sc = new IrStaticCall(cName, ty, args);
        sc.span = span;
        return IrExpr.IrStaticCall(sc);
    }

    /*
     * OneArg - A single-element argument list
     */
    List[IrExpr] func OneArg(IrExpr e) {
        let List[IrExpr] a = new List[IrExpr]();
        a.Add(e);
        return a;
    }

    /*
     * EnsureString - An expression converted to String, by the order section 15.4 of the spec
     * gives: float, char, bool, unsigned, other numeric, then a class's own ToString.
     */
    IrExpr func EnsureString(IrExpr e, ResolveCtx ctx) {
        let IrType ty = Exprs2.TypeOf(e);
        let TextSpan span = Exprs2.SpanOf(e);
        if (Types.IsString(ty)) { return e; }

        if (Types.IsFloat(ty)) {
            return self.StaticCallAt(self.Intrinsic(Roles.StringifyFloat(), ctx, span), self.t.Str(), self.OneArg(e), span);
        }
        if (Types.IsChar(ty)) {
            return self.StaticCallAt(self.Intrinsic(Roles.StringifyChar(), ctx, span), self.t.Str(), self.OneArg(e), span);
        }

        let bool isBool = false;
        match (ty) { case IrPrimType(p) { isBool = p.cName == "bool"; } default { } }
        if (isBool) {
            let String strCls = self.StringClass();
            match (self.FindAsOperator(strCls, ty)) {
                case Some(boolAs) {
                    return self.StaticCallAt(boolAs.cName, self.t.Str(), self.OneArg(e), span);
                }
                case None { }
            }
        }

        if (Types.IsUnsigned(ty)) {
            return self.StaticCallAt(self.Intrinsic(Roles.StringifyUint(), ctx, span), self.t.Str(), self.OneArg(e), span);
        }
        if (Types.IsNumeric(ty)) {
            let bool wide = false;
            match (ty) { case IrPrimType(p) { wide = PrimTypes.IntBits(p.cName) > 32; } default { } }
            let String role = wide ? Roles.StringifyLong() : Roles.StringifyInt();
            return self.StaticCallAt(self.Intrinsic(role, ctx, span), self.t.Str(), self.OneArg(e), span);
        }

        let String cls = self.ClassNameOf(ty);
        if (cls.Length() > 0) {
            match (self.sym.LookupMethod(cls, "ToString")) {
                case Some(ts) {
                    let IrInstanceCall ic = new IrInstanceCall(e, ts.cName, self.t.Str(), new List[IrExpr]());
                    ic.span = span;
                    return IrExpr.IrInstanceCall(ic);
                }
                case None { }
            }
        }

        if (Types.IsError(ty)) { return self.EmptyString(span); }
        self.diag.Error(Codes.TypeMismatch(), ctx.file, span,
            cls.Length() > 0 ? "'" + self.mangler.DisplayName(cls) +
                "' has no 'String func ToString()' to convert it to a String"
                : "'" + self.Describe(ty) + "' cannot be converted to a String");
        return self.EmptyString(span);
    }

    /*
     * EmptyString - The empty string literal, used where a conversion already failed
     */
    IrExpr func EmptyString(TextSpan span) {
        let IrLitString ls = new IrLitString("\"\"", self.t.Str());
        ls.span = span;
        return IrExpr.IrLitString(ls);
    }

    /*
     * StringClass - The declaration bound to the String builtin slot, or the name itself when nothing bound it
     */
    String func StringClass() {
        match (self.sym.builtins.Find(BuiltinTypes.Str())) {
            case Some(c) { return c; }
            case None { return BuiltinTypes.Str(); }
        }
    }

    /*
     * ClassNameOf - The class a type names, following one level of pointer indirection. "" when the type names no class.
     */
    String func ClassNameOf(IrType ty) {
        match (ty) {
            case IrClassRef(cr) { return cr.className; }
            case IrPtrType(pt) { return self.ClassNameOf(pt.inner); }
            default { return ""; }
        }
    }

    /*
     * DirectClassNameOf - The class a type names, WITHOUT following a pointer.
     */
    String func DirectClassNameOf(IrType ty) {
        match (ty) { case IrClassRef(cr) { return cr.className; } default { return ""; } }
    }

    /*
     * IsManagedRef - True for values that participate in reference counting: a class reference, or
     * a union with a managed payload.
     */
    public bool func IsManagedRef(IrType ty) {
        match (ty) {
            case IrClassRef(cr) {
                return self.sym.IsClass(cr.className) && !self.sym.modules.Has(cr.className);
            }
            case IrUnionType(ut) { return self.IsManagedUnion(ut.name, new StringSet()); }
            default { return false; }
        }
    }

    /*
     * IsManagedUnion - True when a union stores a managed value in any variant, directly or nested.
     */
    bool func IsManagedUnion(String name, StringSet visiting) {
        match (self.managedUnionCache.Find(name)) {
            case Some(cached) { return cached; }
            case None { }
        }
        if (!visiting.AddNew(name)) { self.cycleCut = true; return false; }

        let bool outerCut = self.cycleCut;
        self.cycleCut = false;
        let bool managed = false;

        match (self.sym.UnionDef(name)) {
            case Some(variants) {
                let int i = 0;
                while (i < variants.Length() && !managed) {
                    let List[Param] payload = variants.Get(i).variantFields;
                    let int j = 0;
                    while (j < payload.Length() && !managed) {
                        match (payload.Get(j).type) {
                            case NamedSpec(ns) {
                                let String fieldName = ns.Mangled();
                                if (self.sym.IsUnion(fieldName)) {
                                    if (self.IsManagedUnion(fieldName, visiting)) { managed = true; }
                                } else if (self.sym.IsClass(fieldName) &&
                                           !self.sym.modules.Has(fieldName)) {
                                    managed = true;
                                }
                            }
                            default { }
                        }
                        j = j + 1;
                    }
                    i = i + 1;
                }
            }
            case None { }
        }

        visiting.Remove(name);
        if (!self.cycleCut) { self.managedUnionCache.Put(name, managed); }
        self.cycleCut = self.cycleCut || outerCut;
        return managed;
    }

    /*
     * WarnManagedFixedArray - A fixed array is raw storage with no destructor, so whatever it still holds when it dies is leaked.
     */
    void func WarnManagedFixedArray(IrType ty, String what, ResolveCtx ctx, TextSpan span) {
        match (ty) {
            case IrArrayType(at) {
                if (!self.IsManagedRef(at.elem)) { return; }
                let String el = self.Describe(at.elem);
                let List[String] hints = new List[String]();
                hints.Add("a fixed array is raw storage with no destructor, so whatever it still " +
                          "holds when it goes out of scope is leaked; stores into it are counted " +
                          "correctly, so nothing dangles");
                hints.Add("use 'List[" + el + "]' for owned elements, or clear the slots by hand " + "before it dies");
                self.diag.Warn(Codes.ManagedFixedArray(), ctx.file, span,
                    what + " is a fixed array of '" + el + "', whose elements are never released",
                    hints);
            }
            default { }
        }
    }

    /*
     * Relational - The four operators that, unlike '==' and '!=', never derive from one another
     */
    List[String] func Relational() {
        let List[String] r = new List[String]();
        r.Add("<");
        r.Add(">");
        r.Add("<=");
        r.Add(">=");
        return r;
    }

    /*
     * WarnPartialRelationalSet - Warns when a class overloads some relational operators but not their mirrors.
     */
    void func WarnPartialRelationalSet(ClassDecl cd, ResolveCtx ctx) {
        let StringSet declared = new StringSet();
        let List[String] rel = self.Relational();
        let int i = 0;
        while (i < cd.members.Length()) {
            match (cd.members.Get(i)) {
                case OperatorDecl(od) {
                    if (od.params.Length() == 1 && rel.Contains(od.op)) { declared.AddNew(od.op); }
                }
                default { }
            }
            i = i + 1;
        }
        if (declared.ToList().Length() == 0) { return; }

        let List[String] missing = new List[String]();
        if (declared.Has("<") != declared.Has(">")) { missing.Add(declared.Has("<") ? ">" : "<"); }
        if (declared.Has("<=") != declared.Has(">=")) { missing.Add(declared.Has("<=") ? ">=" : "<="); }
        if (missing.Length() == 0) { return; }

        let List[String] have = declared.ToList();
        Algorithms.SortBy(have, StrLess);
        let List[String] haveQ = new List[String]();
        let int h = 0;
        while (h < have.Length()) { haveQ.Add("'" + have.Get(h) + "'"); h = h + 1; }
        let List[String] missQ = new List[String]();
        let int m = 0;
        while (m < missing.Length()) { missQ.Add("'" + missing.Get(m) + "'"); m = m + 1; }

        let String shown = self.mangler.DisplayName(cd.name);
        let List[String] hints = new List[String]();
        hints.Add("relational operators do not derive from one another the way '!=' derives from " +
                  "'==', so '" + missing.Get(0) + "' on two '" + shown + "' values is a type error at every call site");
        hints.Add("declare the mirror, e.g. 'public operator bool func " + missing.Get(0) + "(" + shown + " other) { ... }'");
        self.diag.Warn(Codes.PartialOperatorSet(), ctx.file, cd.span,
            "'" + shown + "' overloads " + String.Join(haveQ, " and ") + " but not " + String.Join(missQ, " or "), hints);
    }

    /*
     * MissingRelationalHint - Explains a relational operator rejected on a type that has some of
     * the family but not this one, which otherwise reads as "not numeric" with no mention of the
     * operators the type does have.
     */
    List[String] func MissingRelationalHint(String lhsClass, String op, IrType left, IrType right) {
        let List[String] hints = new List[String]();
        match (left) {
            case IrEnumType(le) {
                match (right) {
                    case IrEnumType(re) {
                        if (le.name == re.name) {
                            hints.Add("an enum is a set of names, not an ordered range, so '" + op +
                                      "' is not defined on '" + self.mangler.DisplayName(le.name) + "'");
                            hints.Add("compare the values instead: 'a as int " + op + " b as int'");
                            hints.Add("'==' and '!=' do work directly, and 'match' covers one arm per member");
                            return hints;
                        }
                    }
                    default { }
                }
            }
            default { }
        }

        if (lhsClass.Length() == 0) { return hints; }
        let List[String] rel = self.Relational();
        let List[String] have = new List[String]();
        let int i = 0;
        while (i < rel.Length()) {
            if (IsSome(self.sym.LookupOperator(lhsClass, rel.Get(i), 1))) {
                have.Add("'" + rel.Get(i) + "'");
            }
            i = i + 1;
        }
        if (have.Length() == 0) { return hints; }

        let String shown = self.mangler.DisplayName(lhsClass);
        hints.Add("'" + shown + "' overloads " + String.Join(have, " and ") + ", but not '" + op +
                  "' - relational operators are each declared separately, none derives from another");
        hints.Add("add 'public operator bool func " + op + "(" + shown + " other) { ... }'");
        return hints;
    }

    /*
     * WarnUnsafeManagedTemporary - Warns when an unsafe block builds a managed value it therefore never releases.
     */
    void func WarnUnsafeManagedTemporary(IrBlock body, ResolveCtx ctx) {
        let UnsafeAlloc st = new UnsafeAlloc(self);
        match (self.sym.IntrinsicOrNull(Roles.Retain())) { case Some(n) { st.retain = n; } case None { } }
        match (self.sym.IntrinsicOrNull(Roles.Release())) { case Some(n) { st.release = n; } case None { } }
        st.Run(body);
        if (st.handManaged) { return; }
        match (st.found) {
            case None { }
            case Some(site) {
                let List[String] hints = new List[String]();
                hints.Add("'unsafe' turns off reference counting for the whole block, including " +
                          "values like this one that it did not need to be turned off for");
                hints.Add("move it out of the block, or bind it outside and use the binding here");
                self.diag.Warn(Codes.UnsafeAllocatingTemporary(), ctx.file, Exprs2.SpanOf(site),
                    "this builds a '" + self.Describe(Exprs2.TypeOf(site)) +
                    "' inside an 'unsafe' block, where it is never released", hints);
            }
        }
    }

    /*
     * ResolveExpr - One expression, with the source span carried onto the IR node when the
     * resolver did not set a more precise one.
     */
    IrExpr func ResolveExpr(Expr e, ResolveCtx ctx) {
        let ResolveCtx c = ctx;
        if (IsSome(ctx.expected)) {
            let bool keep = false;
            match (e) {
                case CallExpr(x) { keep = true; }
                case TernaryExpr(x) { keep = true; }
                default { }
            }
            if (!keep) { c = ctx.NoExpected(); }
        }
        let IrExpr r = self.ResolveExprCore(e, c);
        if (TS.IsNone(Exprs2.SpanOf(r))) { Exprs2.SetSpan(r, Exprs.Span(e)); }
        return r;
    }

    /*
     * ResolveExprCore - The dispatch over every expression node
     */
    IrExpr func ResolveExprCore(Expr e, ResolveCtx ctx) {
        match (e) {
            case PoisonExpr(p) { return self.Poison(Exprs.Span(e)); }

            case ScopedNameExpr(sn) {
                self.diag.Error(Codes.ScopeNotEnclosing(), ctx.file, sn.span,
                    "a scope qualifier is only meaningful inside a realm or process");
                return self.Poison(Exprs.Span(e));
            }

            case IntLitExpr(il) {
                match (Literals.ParseInt(il.value)) {
                    case Parsed(v, ty, ct) {
                        return IrExpr.IrLitInt(new IrLitInt(v, self.t.Prim(ty), ct));
                    }
                    case Bad {
                        self.diag.Error(Codes.TypeMismatch(), ctx.file, Exprs.Span(e),
                            "integer literal '" + il.value + "' does not fit in 64 bits");
                        return IrExpr.IrLitInt(new IrLitInt(0L, self.t.Int(), Optional[String].None()));
                    }
                }
            }
            case CharLitExpr(cl) { return IrExpr.IrLitChar(new IrLitChar(cl.value, self.t.Char())); }
            case FloatLitExpr(fl) {
                return IrExpr.IrLitFloat(new IrLitFloat(fl.value, self.t.Prim(Literals.FloatType(fl.value))));
            }
            case BoolLitExpr(bl) { return IrExpr.IrLitBool(new IrLitBool(bl.value == "true", self.t.Bool())); }
            case StrLitExpr(sl) {
                self.WarnIfLooksInterpolated(sl, ctx);
                return IrExpr.IrLitString(new IrLitString(sl.value, self.t.Str()));
            }
            case NullExpr(n) { return IrExpr.IrLitNull(new IrLitNull(self.t.Void())); }

            case IdentExpr(ie) { return self.ResolveIdent(ie, ctx); }
            case CastExpr(ce) { return self.ResolveCast(ce, ctx); }
            case PostfixExpr(pf) { return self.ResolvePostfix(pf, ctx); }
            case UnaryExpr(un) { return self.ResolveUnary(un, ctx); }
            case BinExpr(be) { return self.ResolveBin(be, ctx); }
            case CallExpr(ce) { return self.ResolveCall(ce, ctx); }
            case CatchCallExpr(cce) { return self.ResolveCatchCall(cce, ctx); }
            case MemberAccessExpr(ma) { return self.ResolveMemberAccess(ma, ctx); }
            case NewExpr(ne) { return self.ResolveNew(ne, ctx); }
            case ArrayLitExpr(al) { return self.ResolveArrayLit(al, ctx); }
            case IndexExpr(ix) { return self.ResolveIndex(ix, ctx); }
            case GenericTypeRefExpr(g) { return self.ResolveGenericTypeRef(g, ctx); }

            case SizeofExpr(so) {
                self.CheckType(Optional.Some(so.typeName), ctx, so.span, false);
                return IrExpr.IrSizeof(new IrSizeof(self.ResolveTypeSpec(so.typeName), self.t.SizeT()));
            }
            case DefaultExpr(de) {
                self.CheckType(Optional.Some(de.typeName), ctx, de.span, false);
                return IrExpr.IrDefault(new IrDefault(self.ResolveTypeSpec(de.typeName)));
            }
            case AddrOfExpr(ao) { return self.ResolveAddrOf(ao, ctx); }
            case DerefExpr(dr) { return self.ResolveDeref(dr, ctx); }
            case TernaryExpr(te) { return self.ResolveTernary(te, ctx); }
            case InterpStrExpr(istr) {
                let List[IrExpr] parts = new List[IrExpr]();
                let int i = 0;
                while (i < istr.parts.Length()) {
                    parts.Add(self.EnsureString(self.ResolveExpr(istr.parts.Get(i), ctx), ctx));
                    i = i + 1;
                }
                if (parts.Length() == 0) { return self.EmptyString(istr.span); }
                return IrExpr.IrInterp(new IrInterp(parts, self.t.Str()));
            }
            default { return self.Poison(Exprs.Span(e)); }
        }
    }

    /*
     * ResolveCast - 'expr as T'. A user-defined 'as' operator on the DESTINATION class wins over
     * the built-in conversions, which is what makes '42 as String' work.
     */
    IrExpr func ResolveCast(CastExpr ce, ResolveCtx ctx) {
        self.CheckType(Optional.Some(ce.targetType), ctx, ce.span, true);
        let IrExpr inner = self.ResolveExpr(ce.value, ctx);
        let IrType to = self.ResolveTypeSpec(ce.targetType);

        if (!Types.Same(Exprs2.TypeOf(inner), to)) {
            let String destCls = self.DirectClassNameOf(to);
            if (destCls.Length() > 0) {
                match (self.FindAsOperator(destCls, Exprs2.TypeOf(inner))) {
                    case Some(asOp) {
                        self.CheckOperatorAccess(destCls, "as", ctx, ce.span);
                        return self.StaticCallAt(asOp.cName, to, self.OneArg(inner), ce.span);
                    }
                    case None { }
                }
            }
        }
        self.CheckCast(inner, to, ctx);
        return IrExpr.IrCast(new IrCast(to, inner));
    }

    /*
     * ResolvePostfix - 'x++' and 'x--'. On a class they dispatch to a zero-parameter overload that
     * mutates in place and returns void. On anything else they need an lvalue.
     */
    IrExpr func ResolvePostfix(PostfixExpr pf, ResolveCtx ctx) {
        let IrExpr opnd = self.ResolveExpr(pf.operand, ctx);
        let String sym = Ops.PostfixSym(pf.op);

        let String pfCls = self.DirectClassNameOf(Exprs2.TypeOf(opnd));
        if (pfCls.Length() > 0) {
            match (self.sym.LookupOperator(pfCls, sym, 0)) {
                case Some(pfOp) {
                    self.CheckOperatorAccess(pfCls, sym, ctx, pf.span);
                    return self.StaticCallAt(pfOp.cName, self.t.Void(), self.OneArg(opnd), pf.span);
                }
                case None { }
            }
        }

        if (Types.IsError(Exprs2.TypeOf(opnd))) { return self.Poison(pf.span); }

        if (!self.IsStorage(opnd)) {
            self.diag.Error(Codes.NotAnLvalue(), ctx.file, pf.span,
                "'" + sym + "' needs a variable, field, or element to modify");
        } else {
            let bool isPtr = false;
            match (Exprs2.TypeOf(opnd)) { case IrPtrType(p) { isPtr = true; } default { } }
            if (isPtr) {
                if (!ctx.inUnsafe) {
                    self.diag.Error(Codes.UnsafeRequired(), ctx.file, pf.span,
                        "pointer '" + sym + "' requires an 'unsafe' block");
                }
            } else if (!self.IsArith(Exprs2.TypeOf(opnd))) {
                self.diag.Error(Codes.TypeMismatch(), ctx.file, pf.span,
                    "'" + sym + "' requires a numeric operand, got '" +
                    self.Describe(Exprs2.TypeOf(opnd)) + "'");
            }
        }
        return IrExpr.IrPostfix(new IrPostfix(pf.op, opnd, Exprs2.TypeOf(opnd)));
    }

    /*
     * IsStorage - True for the expression forms that name storage and so may be modified
     */
    bool func IsStorage(IrExpr e) {
        match (e) {
            case IrVar(x) { return true; }
            case IrGlobal(x) { return true; }
            case IrFieldLoad(x) { return true; }
            case IrIndex(x) { return true; }
            case IrDeref(x) { return true; }
            default { return false; }
        }
    }

    /*
     * ResolveAddrOf - '&x', which needs unsafe and needs something that has an address
     */
    IrExpr func ResolveAddrOf(AddrOfExpr ao, ResolveCtx ctx) {
        if (!ctx.inUnsafe) {
            self.diag.Error(Codes.UnsafeRequired(), ctx.file, ao.span, "address-of '&' requires an 'unsafe' block");
        }
        let IrExpr target = self.ResolveExpr(ao.target, ctx);
        if (Types.IsError(Exprs2.TypeOf(target))) { return self.Poison(ao.span); }

        let bool ok = self.IsStorage(target);
        match (target) { case IrSelfExpr(x) { ok = true; } default { } }
        if (!ok) {
            let List[String] hints = new List[String]();
            hints.Add("bind the value to a local first, then take its address");
            self.diag.Error(Codes.NotAnLvalue(), ctx.file, ao.span,
                "address-of '&' needs a variable, field, or element; this operand has no address",
                hints);
        }
        return IrExpr.IrAddrOf(new IrAddrOf(target, self.t.Ptr(Exprs2.TypeOf(target))));
    }

    /*
     * ResolveDeref - '*p', which needs unsafe and needs a pointer
     */
    IrExpr func ResolveDeref(DerefExpr dr, ResolveCtx ctx) {
        if (!ctx.inUnsafe) {
            self.diag.Error(Codes.UnsafeRequired(), ctx.file, dr.span, "pointer dereference '*' requires an 'unsafe' block");
        }
        let IrExpr ptr = self.ResolveExpr(dr.ptr, ctx);
        if (Types.IsError(Exprs2.TypeOf(ptr))) { return self.Poison(dr.span); }

        let IrType inner = self.t.Error();
        match (Exprs2.TypeOf(ptr)) {
            case IrPtrType(pt) { inner = pt.inner; }
            default {
                self.diag.Error(Codes.TypeMismatch(), ctx.file, dr.span,
                    "pointer dereference '*' requires a pointer, got '" +
                    self.Describe(Exprs2.TypeOf(ptr)) + "'");
            }
        }
        return IrExpr.IrDeref(new IrDeref(ptr, inner));
    }

    /*
     * ResolveTernary - 'c ? a : b'. The two arms are unified, and a throwing call is forbidden in
     * all three positions, since there would be nowhere to put its result.
     */
    IrExpr func ResolveTernary(TernaryExpr te, ResolveCtx ctx) {
        let IrExpr cond = self.ResolveExpr(te.cond, ctx);
        self.ForbidNestedThrows(cond, ctx, false);
        self.CheckCondition(cond, ctx, false);

        let IrExpr then = self.ResolveExpr(te.then, ctx);
        let IrExpr els = self.ResolveExpr(te.otherwise, ctx);
        self.ForbidNestedThrows(then, ctx, false);
        self.ForbidNestedThrows(els, ctx, false);

        if (Types.IsError(Exprs2.TypeOf(then)) || Types.IsError(Exprs2.TypeOf(els))) {
            return self.Poison(te.span);
        }
        match (self.UnifyTernary(then, els)) {
            case Some(u) {
                return IrExpr.IrTernary(new IrTernary(cond, self.CoerceTo(then, u), self.CoerceTo(els, u), u));
            }
            case None {
                self.diag.Error(Codes.TypeMismatch(), ctx.file, te.span,
                    "ternary branches have incompatible types '" +
                    self.Describe(Exprs2.TypeOf(then)) + "' and '" +
                    self.Describe(Exprs2.TypeOf(els)) + "'");
                return IrExpr.IrTernary(new IrTernary(cond, then, els, Exprs2.TypeOf(then)));
            }
        }
    }

    /*
     * ResolveUnary - '!', '-' and '~'. Each dispatches to a zero-parameter overload when the
     * operand is a class that declares one.
     */
    IrExpr func ResolveUnary(UnaryExpr un, ResolveCtx ctx) {
        let IrExpr operand = self.ResolveExpr(un.operand, ctx);
        if (Types.IsError(Exprs2.TypeOf(operand))) { return self.Poison(un.span); }

        let String sym = Ops.UnSym(un.op);
        let String opCls = self.DirectClassNameOf(Exprs2.TypeOf(operand));
        if (opCls.Length() > 0) {
            match (self.sym.LookupOperator(opCls, sym, 0)) {
                case Some(uop) {
                    self.CheckOperatorAccess(opCls, sym, ctx, un.span);
                    return self.StaticCallAt(uop.cName, self.ResolveType(uop.type), self.OneArg(operand), un.span);
                }
                case None { }
            }
        }

        let IrType ot = Exprs2.TypeOf(operand);
        let bool isBool = false;
        match (ot) { case IrPrimType(p) { isBool = p.cName == "bool"; } default { } }

        if (un.op == UnOp.Not && !isBool) {
            self.diag.Error(Codes.TypeMismatch(), ctx.file, un.span,
                "operator '!' requires 'bool', got '" + self.Describe(ot) + "'");
        } else if (un.op == UnOp.Neg && !self.IsArith(ot)) {
            self.diag.Error(Codes.TypeMismatch(), ctx.file, un.span,
                "unary '-' requires a numeric operand, got '" + self.Describe(ot) + "'");
        } else if (un.op == UnOp.BitNot && !self.IsInteger(ot)) {
            self.diag.Error(Codes.TypeMismatch(), ctx.file, un.span,
                "operator '~' requires an integer operand, got '" + self.Describe(ot) + "'");
        }

        let IrType rt = un.op == UnOp.Not ? self.t.Bool() : ot;
        return IrExpr.IrUnaryOp(new IrUnaryOp(un.op, operand, rt));
    }

    /*
     * CheckOpArg - Coerces and checks the right operand of a user-defined binary operator against
     * the parameter it declares
     */
    IrExpr func CheckOpArg(Symbol op, IrExpr right, ResolveCtx ctx) {
        match (op.sig) {
            case None { return right; }
            case Some(g) {
                if (g.params.Length() != 1) { return right; }
                let IrType pt = self.ResolveTypeSpec(g.params.Get(0).type);
                let IrExpr coerced = self.Coerce(right, pt, ctx);
                let bool isResult = false;
                match (Exprs2.TypeOf(coerced)) { case IrResultType(r) { isResult = true; } default { } }
                if (!isResult && !self.Assignable(coerced, pt)) {
                    let String owner = "";
                    match (op.owner) { case Some(o) { owner = o; } case None { } }
                    self.diag.Error(Codes.ArgTypeMismatch(), ctx.file, Exprs2.SpanOf(coerced),
                        "operator '" + op.name + "' on '" + self.mangler.DisplayName(owner) +
                        "' takes '" + self.Describe(pt) + "', got '" +
                        self.Describe(Exprs2.TypeOf(coerced)) + "'");
                }
                return coerced;
            }
        }
    }

    /*
     * ResolveBin - A binary expression. The order of the arms IS the language's dispatch order.
     */
    IrExpr func ResolveBin(BinExpr be, ResolveCtx ctx) {
        let IrExpr left = self.ResolveExpr(be.left, ctx);
        let IrExpr right = self.ResolveExpr(be.right, ctx);
        if (Types.IsError(Exprs2.TypeOf(left)) || Types.IsError(Exprs2.TypeOf(right))) {
            return self.Poison(be.span);
        }

        let IrType lt = Exprs2.TypeOf(left);
        let IrType rt = Exprs2.TypeOf(right);
        let String sym = Ops.BinSym(be.op);
        let bool isEq = be.op == BinOp.Eq || be.op == BinOp.Ne;

        if (be.op == BinOp.Add && (Types.IsString(lt) || Types.IsString(rt))) {
            let String stringClass = self.StringClass();
            let String cn = "";
            match (self.sym.LookupOperator(stringClass, "+")) {
                case Some(sop) { cn = sop.cName; }
                case None {
                    self.diag.Error(Codes.MissingIntrinsic(), ctx.file, be.span,
                        "String defines no '+' operator for concatenation");
                    cn = self.mangler.Operator(stringClass, "+", new List[Param](), false);
                }
            }
            let List[IrExpr] args = new List[IrExpr]();
            args.Add(self.EnsureString(left, ctx));
            args.Add(self.EnsureString(right, ctx));
            return self.StaticCallAt(cn, self.t.Str(), args, be.span);
        }

        let bool eitherNull = false;
        match (left) { case IrLitNull(x) { eitherNull = true; } default { } }
        match (right) { case IrLitNull(x) { eitherNull = true; } default { } }
        if (isEq && eitherNull) {
            if (!self.ComparableEq(left, right)) { self.ReportNotComparable(sym, lt, rt, ctx, be.span); }
            return IrExpr.IrBinOp(new IrBinOp(be.op, left, right, self.t.Bool()));
        }

        let String lhsClass = self.DirectClassNameOf(lt);
        if (lhsClass.Length() > 0) {
            match (self.sym.LookupOperator(lhsClass, sym, 1)) {
                case Some(op) {
                    self.CheckOperatorAccess(lhsClass, sym, ctx, be.span);
                    let IrExpr arg = self.CheckOpArg(op, right, ctx);
                    let List[IrExpr] args = new List[IrExpr]();
                    args.Add(left);
                    args.Add(arg);
                    return self.StaticCallAt(op.cName, self.ResolveType(op.type), args, be.span);
                }
                case None { }
            }
        }

        // '==' and '!=' DERIVE from each other: declaring only one gives you both
        if (isEq && lhsClass.Length() > 0) {
            let String mirror = be.op == BinOp.Eq ? "!=" : "==";
            match (self.sym.LookupOperator(lhsClass, mirror, 1)) {
                case Some(eqOp) {
                    let bool retsBool = false;
                    match (self.ResolveType(eqOp.type)) {
                        case IrPrimType(p) { retsBool = p.cName == "bool"; }
                        default { }
                    }
                    if (retsBool) {
                        self.CheckOperatorAccess(lhsClass, mirror, ctx, be.span);
                        let IrExpr arg = self.CheckOpArg(eqOp, right, ctx);
                        let List[IrExpr] args = new List[IrExpr]();
                        args.Add(left);
                        args.Add(arg);
                        let IrExpr call = self.StaticCallAt(eqOp.cName, self.t.Bool(), args, be.span);
                        return IrExpr.IrUnaryOp(new IrUnaryOp(UnOp.Not, call, self.t.Bool()));
                    }
                }
                case None { }
            }
        }

        // Pointer arithmetic
        let bool lIsPtr = false;
        match (lt) { case IrPtrType(p) { lIsPtr = true; } default { } }
        if (lIsPtr && (be.op == BinOp.Add || be.op == BinOp.Sub) && Types.IsNumeric(rt)) {
            if (!ctx.inUnsafe) {
                self.diag.Error(Codes.UnsafeRequired(), ctx.file, be.span, "pointer arithmetic requires an 'unsafe' block");
            }
            return IrExpr.IrBinOp(new IrBinOp(be.op, left, right, lt));
        }

        // '&&' and '||' are not overloadable and take bool only
        if (be.op == BinOp.And || be.op == BinOp.Or) {
            if (!self.IsBoolType(lt) || !self.IsBoolType(rt)) {
                self.diag.Error(Codes.TypeMismatch(), ctx.file, be.span,
                    "operator '" + sym + "' requires 'bool' operands, got '" +
                    self.Describe(lt) + "' and '" + self.Describe(rt) + "'");
            }
            return IrExpr.IrBinOp(new IrBinOp(be.op, left, right, self.t.Bool()));
        }

        // Two values of one union type compare through that union's generated structural equality
        if (isEq) {
            match (lt) {
                case IrUnionType(lu) {
                    match (rt) {
                        case IrUnionType(ru) {
                            if (lu.name == ru.name) {
                                self.WarnOnUnionComparison(lu.name, ctx, be.span);
                                let List[IrExpr] args = new List[IrExpr]();
                                args.Add(left);
                                args.Add(right);
                                let IrExpr call = self.StaticCallAt(self.mangler.UnionEq(lu.name), self.t.Bool(), args, be.span);
                                if (be.op == BinOp.Eq) { return call; }
                                return IrExpr.IrUnaryOp(new IrUnaryOp(UnOp.Not, call, self.t.Bool()));
                            }
                        }
                        default { }
                    }
                }
                default { }
            }
        }

        if (isEq) {
            if (!self.ComparableEq(left, right)) { self.ReportNotComparable(sym, lt, rt, ctx, be.span); }
            return IrExpr.IrBinOp(new IrBinOp(be.op, left, right, self.t.Bool()));
        }

        // Relational
        if (be.op == BinOp.Lt || be.op == BinOp.Gt || be.op == BinOp.Le || be.op == BinOp.Ge) {
            if (!(self.IsArith(lt) && self.IsArith(rt))) {
                self.diag.Error(Codes.TypeMismatch(), ctx.file, be.span,
                    "operator '" + sym + "' requires numeric operands, got '" + self.Describe(lt) +
                    "' and '" + self.Describe(rt) + "'", self.MissingRelationalHint(lhsClass, sym, lt, rt));
            } else {
                self.CheckMixedSignedness(be.op, left, right, ctx, be.span);
            }
            let IrType ct = self.NumRank(lt) >= self.NumRank(rt) ? lt : rt;
            return IrExpr.IrBinOp(new IrBinOp(be.op, self.InType(left, ct), self.InType(right, ct), self.t.Bool()));
        }

        // Bitwise and shifts
        if (be.op == BinOp.BitAnd || be.op == BinOp.BitOr || be.op == BinOp.BitXor ||
            be.op == BinOp.Shl || be.op == BinOp.Shr) {
            if (!(self.IsInteger(lt) && self.IsInteger(rt))) {
                self.diag.Error(Codes.TypeMismatch(), ctx.file, be.span,
                    "operator '" + sym + "' requires integer operands, got '" + self.Describe(lt) +
                    "' and '" + self.Describe(rt) + "'");
            }
            self.CheckShiftCount(be.op, lt, right, ctx, Exprs.Span(be.right));

            // A shift resolves at the LEFT operand's type. The count keeps its own
            if (be.op == BinOp.Shl || be.op == BinOp.Shr) {
                return IrExpr.IrBinOp(new IrBinOp(be.op, self.InType(left, lt), right, lt));
            }
            let IrType bt = self.NumRank(lt) >= self.NumRank(rt) ? lt : rt;
            return IrExpr.IrBinOp(new IrBinOp(be.op, self.InType(left, bt), self.InType(right, bt), bt));
        }

        // Arithmetic
        if (!(self.IsArith(lt) && self.IsArith(rt))) {
            self.diag.Error(Codes.TypeMismatch(), ctx.file, be.span,
                "operator '" + sym + "' cannot be applied to '" + self.Describe(lt) + "' and '" +
                self.Describe(rt) + "'");
        }
        if (be.op == BinOp.Mod && self.IsArith(lt) && self.IsArith(rt) &&
            !(self.IsInteger(lt) && self.IsInteger(rt))) {
            let List[String] hints = new List[String]();
            hints.Add("for a floating-point remainder, call the library's Math function instead");
            self.diag.Error(Codes.TypeMismatch(), ctx.file, be.span,
                "operator '%' requires integer operands, got '" + self.Describe(lt) + "' and '" +
                self.Describe(rt) + "'", hints);
        }

        self.CheckZeroDivisor(be.op, right, ctx, Exprs.Span(be.right));
        self.CheckMixedSignedness(be.op, left, right, ctx, be.span);
        self.WarnOnCharAddition(be.op, lt, rt, ctx, be.span);
        let IrType ty = self.NumRank(lt) >= self.NumRank(rt) ? lt : rt;
        return IrExpr.IrBinOp(new IrBinOp(be.op, self.InType(left, ty), self.InType(right, ty), ty));
    }

    /*
     * IsBoolType - True for exactly 'bool'
     */
    bool func IsBoolType(IrType ty) {
        match (ty) { case IrPrimType(p) { return p.cName == "bool"; } default { return false; } }
    }

    /*
     * ReportNotComparable - The shared 'these two can't be compared' diagnostic
     */
    void func ReportNotComparable(String sym, IrType lt, IrType rt, ResolveCtx ctx, TextSpan span) {
        self.diag.Error(Codes.TypeMismatch(), ctx.file, span,
            "'" + sym + "' operands are not comparable: '" + self.Describe(lt) + "' and '" +
            self.Describe(rt) + "'");
    }

    /*
     * WarnOnCharAddition - '+' on two chars adds codepoints. It doesn't join text, and that is
     * almost never what was meant
     */
    void func WarnOnCharAddition(BinOp op, IrType l, IrType r, ResolveCtx ctx, TextSpan span) {
        if (op != BinOp.Add || !Types.IsChar(l) || !Types.IsChar(r)) { return; }
        let List[String] hints = new List[String]();
        hints.Add("the result is a 'char', so ''a' + 'b'' is codepoint 195, not \"ab\"");
        hints.Add("to build text, convert one side first: 'a as String + b'");
        hints.Add("if the codepoint arithmetic is what you meant, say so with a cast: " + "'a as int + b as int'");
        self.diag.Warn(Codes.CharArithmetic(), ctx.file, span,
            "'+' on two 'char' values adds their codepoints; it does not join them into text", hints);
    }

    /*
     * CheckShiftCount - Rejects a literal shift count outside [0, width).
     */
    void func CheckShiftCount(BinOp op, IrType shifted, IrExpr count, ResolveCtx ctx, TextSpan span) {
        if (op != BinOp.Shl && op != BinOp.Shr) { return; }
        match (self.LiteralValue(count)) {
            case None { }
            case Some(n) {
                match (shifted) {
                    case IrPrimType(p) {
                        let int bits = PrimTypes.IntBits(p.cName);
                        if (bits <= 0) { return; }
                        if (n >= 0L && n < (bits as int64)) { return; }
                        let List[String] hints = new List[String]();
                        hints.Add(n < 0L
                            ? "a negative shift count is undefined behaviour"
                            : "the count must be between 0 and " + Int.ToString(bits - 1));
                        self.diag.Error(Codes.BadShiftCount(), ctx.file, span,
                            "shift count " + Long.ToString(n) + " is out of range for '" +
                            self.Describe(shifted) + "' (" + Int.ToString(bits) + " bits)", hints);
                    }
                    default { }
                }
            }
        }
    }

    /*
     * CheckZeroDivisor - Rejects a literally zero integer divisor. It traps at runtime on every
     * target, so there is no program for which it is correct.
     */
    void func CheckZeroDivisor(BinOp op, IrExpr divisor, ResolveCtx ctx, TextSpan span) {
        if (op != BinOp.Div && op != BinOp.Mod) { return; }
        if (!self.IsInteger(Exprs2.TypeOf(divisor))) { return; }
        match (self.LiteralValue(divisor)) {
            case None { return; }
            case Some(n) { if (n != 0L) { return; } }
        }
        let List[String] hints = new List[String]();
        hints.Add("this traps at runtime; guard the divisor or use a non-zero constant");
        self.diag.Error(Codes.DivisionByZero(), ctx.file, span,
            "integer " + (op == BinOp.Div ? "division" : "remainder") + " by a literal zero", hints);
    }

    /*
     * CheckMixedSignedness - Rejects a signed operand mixed with an unsigned one for the operators
     * whose ANSWER, not merely whose result type, depends on which signedness wins.
     */
    void func CheckMixedSignedness(BinOp op, IrExpr left, IrExpr right, ResolveCtx ctx, TextSpan span) {
        if (op != BinOp.Div && op != BinOp.Mod && op != BinOp.Lt && op != BinOp.Gt &&
            op != BinOp.Le && op != BinOp.Ge) { return; }

        let IrType l = Exprs2.TypeOf(left);
        let IrType r = Exprs2.TypeOf(right);

        let bool lPrim = false;
        let bool rPrim = false;
        let bool lUns = false;
        let bool rUns = false;

        match (l) { case IrPrimType(p) { lPrim = true; lUns = PrimTypes.IsUnsignedCanon(p.cName); } default { } }
        match (r) { case IrPrimType(p) { rPrim = true; rUns = PrimTypes.IsUnsignedCanon(p.cName); } default { } }
        if (!lPrim || !rPrim) { return; }
        if (lUns == rUns) { return; }

        let IrExpr signedSide = lUns ? right : left;
        let IrType signed = lUns ? r : l;
        let IrType unsigned = lUns ? l : r;

        match (self.LiteralValue(signedSide)) {
            case Some(known) {
                if (known >= 0L && self.FitsInType(known, unsigned)) { return; }
            }
            case None { }
        }

        let IrType target = self.NumRank(l) >= self.NumRank(r) ? l : r;
        let bool targetUns = false;
        match (target) { case IrPrimType(p) { targetUns = PrimTypes.IsUnsignedCanon(p.cName); } default { } }
        if (!targetUns && self.NumRank(unsigned) < self.NumRank(signed)) { return; }

        let String verb = (op == BinOp.Div || op == BinOp.Mod) ? "compute" : "compare";
        let IrType lost = targetUns ? signed : unsigned;
        let String lostAs = targetUns ? "negative values wrap" : "large values go negative";

        let List[String] hints = new List[String]();
        hints.Add("'" + Ops.BinSym(op) + "' resolves at '" + self.Describe(target) + "', so the '" +
                  self.Describe(lost) + "' side converts into it and " + lostAs +
                  " - which changes the answer rather than just its type");
        hints.Add("cast the side you mean: 'x as " + self.Describe(signed) + "' to " + verb +
                  " as signed, or 'x as " + self.Describe(unsigned) + "' to " + verb + " as unsigned");
        if (self.NumRank(signed) < 5 && self.NumRank(unsigned) < 5) {
            hints.Add("or widen both sides to 'int64', which holds every value of either type");
        }
        self.diag.Error(Codes.MixedSignedness(), ctx.file, span,
            "operator '" + Ops.BinSym(op) + "' mixes signed '" + self.Describe(signed) +
            "' with unsigned '" + self.Describe(unsigned) + "'", hints);
    }

    /*
     * FitsInType - True when a known constant is representable in a primitive.
     */
    bool func FitsInType(int64 n, IrType ty) {
        match (ty) {
            case IrPrimType(p) {
                let int bits = PrimTypes.IntBits(p.cName);
                if (bits == 0 || bits == 1 || bits == 64) { return true; }
                let bool unsigned = PrimTypes.IsUnsignedCanon(p.cName);
                return n >= self.RangeLo(bits, unsigned) && n <= self.RangeHi(bits, unsigned);
            }
            default { return true; }
        }
    }

    /*
     * ResolveIdent - A bare name. 'true', 'false', 'null' and 'self' are resolved here instead of
     * being keywords, which is why 'self' outside an instance method is an undefined-name error
     * with a message that says which of the two reasons applies.
     */
    IrExpr func ResolveIdent(IdentExpr ie, ResolveCtx ctx) {
        let String name = ie.name;
        if (name == "true") { return IrExpr.IrLitBool(new IrLitBool(true, self.t.Bool())); }
        if (name == "false") { return IrExpr.IrLitBool(new IrLitBool(false, self.t.Bool())); }
        if (name == "null") { return IrExpr.IrLitNull(new IrLitNull(self.t.Void())); }
        if (name == "self") {
            if (!ctx.isStatic && ctx.curClass.Length() > 0) {
                return IrExpr.IrSelfExpr(new IrSelfExpr(ctx.curClass, self.t.ClassRef(ctx.curClass)));
            }
            self.diag.Error(Codes.UndefinedVariable(), ctx.file, ie.span,
                ctx.curClass.Length() == 0
                    ? "'self' is only valid inside an instance method"
                    : "'self' is not available in a static context");
            return IrExpr.IrSelfExpr(new IrSelfExpr(ctx.curClass, self.t.ClassRef(ctx.curClass)));
        }

        match (ctx.locals.Lookup(name)) {
            case Some(lt) { return IrExpr.IrVar(new IrVar(name, lt, ctx.locals.IsRef(name))); }
            case None { }
        }
        match (self.processState.Find(name)) {
            case Some(slot) {
                self.ReportPendingProcessState(name, ctx, ie.span);
                return slot;
            }
            case None { }
        }

        if (self.ClassInScope(name)) {
            return IrExpr.IrVar(new IrVar(name, self.t.ClassRef(name), false));
        }
        let Optional[Symbol] fsym = self.LookupFreeFuncVisible(name);
        if (self.FuncInScope(fsym)) {
            match (fsym) {
                case Some(f) { return self.FuncRefValue(f, name, ie, ctx); }
                case None { }
            }
        }
        let String msg = "";
        if (self.sym.IsField(ctx.curClass, name)) {
            msg = ctx.isStatic
                ? "'" + name + "' is an instance field and cannot be used in a static context"
                : "'" + name + "' is a field; write 'self." + name + "'";
        } else if (self.sym.IsClass(name)) {
            msg = "'" + self.mangler.DisplayName(name) + "' is not in scope; import its module";
        } else if (!self.ReportNotVisible("name", name, ctx.file, ie.span)) {
            msg = "'" + name + "' is not defined";
        }
        if (msg.Length() > 0) {
            self.diag.Error(Codes.UndefinedVariable(), ctx.file, ie.span, msg);
        }
        return IrExpr.IrVar(new IrVar(name, self.t.Error(), false));
    }

    /*
     * FuncRefValue - A function used as a value. Four shapes can't be one, and each says why.
     */
    IrExpr func FuncRefValue(Symbol f, String name, IdentExpr ie, ResolveCtx ctx) {
        if (self.sym.IsOverloadedFunc(name)) {
            self.diag.Error(Codes.AmbiguousOverload(), ctx.file, ie.span,
                "cannot take the address of overloaded function '" + name + "'");
            return self.Poison(ie.span);
        }
        match (f.sig) {
            case None { return self.Poison(ie.span); }
            case Some(g) {
                if (g.isEntry) {
                    self.diag.Error(Codes.CallToEntry(), ctx.file, ie.span,
                        "'" + name + "' is an entry point and cannot be used as a value");
                    return self.Poison(ie.span);
                }
                if (g.isThrows) {
                    self.diag.Error(Codes.TypeMismatch(), ctx.file, ie.span,
                        "'" + name + "' is a 'throws' function and cannot be used as a " +
                        "function-pointer value");
                    return IrExpr.IrVar(new IrVar(name, self.t.Int(), false));
                }
                let int i = 0;
                while (i < g.params.Length()) {
                    if (g.params.Get(i).isRef) {
                        self.diag.Error(Codes.TypeMismatch(), ctx.file, ie.span,
                            "'" + name + "' has a 'ref' parameter and cannot be used as a " +
                            "function-pointer value (func(...) -> R types cannot express which " +
                            "parameters are 'ref')");
                        return IrExpr.IrVar(new IrVar(name, self.t.Int(), false));
                    }
                    i = i + 1;
                }
                let List[IrType] ps = new List[IrType]();
                let int j = 0;
                while (j < g.params.Length()) {
                    ps.Add(self.ResolveTypeSpec(g.params.Get(j).type));
                    j = j + 1;
                }
                return IrExpr.IrFuncRef(new IrFuncRef(f.cName, self.FnPtr(self.ResolveType(g.returnType), ps)));
            }
        }
    }

    /*
     * ResolveMemberAccess - 'obj.member'. An enum constant and a union variant are both written
     * this way and neither is a field, so both are recognised before anything is resolved.
     */
    IrExpr func ResolveMemberAccess(MemberAccessExpr ma, ResolveCtx ctx) {
        match (ma.object) {
            case IdentExpr(eid) {
                if (IsNone(ctx.locals.Lookup(eid.name))) {
                    if (self.sym.IsEnum(eid.name)) {
                        if (!self.sym.IsEnumMember(eid.name, ma.member)) {
                            self.diag.Error(Codes.UndefinedVariable(), ctx.file, ma.span,
                                "enum '" + eid.name + "' has no member '" + ma.member + "'");
                        }
                        let IrEnumConst ec = new IrEnumConst(eid.name, ma.member, self.t.EnumType(eid.name));
                        ec.span = ma.span;
                        return IrExpr.IrEnumConst(ec);
                    }
                    if (self.sym.IsUnion(eid.name)) {
                        return self.ReportUnionMemberAccess(eid.name, ma, ctx);
                    }
                }
            }
            default { }
        }

        let IrExpr obj = self.ResolveExpr(ma.object, ctx);
        if (Types.IsError(Exprs2.TypeOf(obj))) { return self.Poison(ma.span); }

        let String cls = self.ClassNameOf(Exprs2.TypeOf(obj));
        if (cls.Length() == 0) {
            self.diag.Error(Codes.UndefinedVariable(), ctx.file, ma.span,
                "'" + self.Describe(Exprs2.TypeOf(obj)) + "' has no member '" + ma.member +
                "'; only class types have fields");
            return self.Poison(ma.span);
        }

        let IrType fieldType = self.t.Int();
        match (self.sym.FieldType(cls, ma.member)) {
            case Some(ft) {
                fieldType = self.ResolveTypeSpec(ft);
                self.CheckMemberAccess(cls, ma.member, ctx, ma.span);
            }
            case None {
                if (self.notVisible.Has(ctx.file + "|" + cls)) { return self.Poison(ma.span); }
                if (!self.HasOpaqueFields(cls)) {
                    self.diag.Error(Codes.UndefinedVariable(), ctx.file, ma.span,
                        "'" + self.mangler.DisplayName(cls) + "' has no field '" + ma.member + "'");
                }
            }
        }
        return IrExpr.IrFieldLoad(new IrFieldLoad(obj, ma.member, fieldType));
    }

    /*
     * ReportUnionMemberAccess - 'U.Variant' without parentheses.
     */
    IrExpr func ReportUnionMemberAccess(String uname, MemberAccessExpr ma, ResolveCtx ctx) {
        let bool known = false;
        match (self.sym.UnionDef(uname)) {
            case Some(variants) {
                let int i = 0;
                while (i < variants.Length()) {
                    if (variants.Get(i).name == ma.member) { known = true; }
                    i = i + 1;
                }
            }
            case None { }
        }
        if (known) {
            let List[String] hints = new List[String]();
            hints.Add("construct it by calling it: '" + uname + "." + ma.member + "()'");
            self.diag.Error(Codes.UndefinedVariable(), ctx.file, ma.span,
                "'" + uname + "." + ma.member + "' is a union variant, not a field", hints);
        } else {
            self.diag.Error(Codes.UndefinedVariable(), ctx.file, ma.span,
                "union '" + uname + "' has no variant '" + ma.member + "'");
        }
        let IrUnionConstruct uc = new IrUnionConstruct(self.t.UnionType(uname), 0, new List[IrExpr]());
        uc.span = ma.span;
        return IrExpr.IrUnionConstruct(uc);
    }

    // TODO: resolve statements, calls coercion, ResolveClass/Process/Union/Enum, and safety walks
}
