/*
 * parser.ts - Recursive-descent parser for editor tooling
 *
 * Author: u/ApparentlyPlus
 */

// Direct port of Appa/src/Syntax/Parser.cs's control flow and diagnostics. This is a
// diagnostics-only parser: it walks the token stream exactly like the real recursive
// descent parser (same grammar, same order of checks, same error codes/messages/hints)
// but doesn't build a retained AST, since the language server only needs to know
// *whether and where* a file fails to parse, not to re-emit or transform it. Where the
// real parser returns an AST node, this returns void and simply keeps advancing.
import { Codes, ParseError, Span } from './codes';
import { TK, Token } from './token';

const Modifiers = {
  None: 0,
  Static: 1,
  Public: 2,
  Private: 4,
} as const;

const ASSIGN_KINDS = new Set<TK>([
  TK.Eq, TK.PlusEq, TK.MinusEq, TK.StarEq, TK.SlashEq, TK.PercentEq,
  TK.AmpEq, TK.PipeEq, TK.CaretEq, TK.ShlEq, TK.ShrEq,
]);

const PRIM_KINDS = new Set<TK>([
  TK.TBool, TK.TInt, TK.TChar, TK.TFloat, TK.TDouble, TK.TShort, TK.TVoid, TK.TPrim,
]);

const KIND_NAMES: Partial<Record<TK, string>> = {
  [TK.Ident]: 'an identifier',
  [TK.IntLit]: 'an integer literal',
  [TK.FloatLit]: 'a float literal',
  [TK.StrLit]: 'a string literal',
  [TK.InterpStrEnd]: "the closing '\"' of the interpolated string",
  [TK.LParen]: "'('", [TK.RParen]: "')'",
  [TK.LBrace]: "'{'", [TK.RBrace]: "'}'",
  [TK.LBrack]: "'['", [TK.RBrack]: "']'",
  [TK.Semi]: "';'", [TK.Comma]: "','", [TK.Colon]: "':'",
  [TK.Dot]: "'.'", [TK.Eq]: "'='", [TK.Arrow]: "'->'",
  [TK.EOF]: 'end of file',
};

const MAX_DEPTH = 200;

export class Parser {
  private readonly tokens: Token[];
  private pp = 0;
  private pe = 0;
  private depth = 0;

  constructor(tokens: Token[]) {
    this.tokens = tokens;
  }

  // #region Core stream helpers

  private get cur(): Token {
    return this.tokens[this.pp];
  }
  private peek(n = 1): Token {
    return this.pp + n < this.tokens.length ? this.tokens[this.pp + n] : this.tokens[this.tokens.length - 1];
  }
  private advance(): Token {
    const t = this.cur;
    this.pe = t.span.start + t.span.length;
    if (this.pp < this.tokens.length - 1) this.pp++;
    return t;
  }
  private to(start: number): Span {
    return { start, length: Math.max(0, this.pe - start) };
  }
  private expect(k: TK): Token {
    if (this.cur.kind !== k) this.fail(`expected ${this.kindName(k)}, found ${this.found()}`);
    return this.advance();
  }
  private found(): string {
    return this.cur.kind === TK.EOF ? 'end of file' : `'${this.cur.value}'`;
  }
  private kindName(k: TK): string {
    return KIND_NAMES[k] ?? `'${TK[k].toLowerCase()}'`;
  }
  private at(k: TK): boolean {
    return this.cur.kind === k;
  }
  private try_(k: TK): boolean {
    if (this.at(k)) { this.advance(); return true; }
    return false;
  }
  private atP(v: string): boolean {
    return this.cur.kind === TK.Punct && this.cur.value === v;
  }
  private fail(m: string, code: string = Codes.Syntax, hints?: string[]): never {
    throw new ParseError(this.cur.span, m, code, hints);
  }
  private failAt(span: Span, m: string, code: string = Codes.Syntax, hints?: string[]): never {
    throw new ParseError(span, m, code, hints);
  }
  private isAssignTk(k: TK): boolean {
    return ASSIGN_KINDS.has(k);
  }
  private noAssignHere(where: string, hint: string): void {
    if (this.isAssignTk(this.cur.kind))
      this.fail(
        `assignment is a statement in Gata, not an expression, and cannot appear in ${where}`,
        Codes.AssignInExpr,
        [hint],
      );
  }
  private enterDepth(): void {
    if (++this.depth > MAX_DEPTH) this.fail('nested too deeply');
  }
  private exitDepth(): void {
    this.depth--;
  }

  // #endregion

  // #region Annotations

  private parseAnnotations(): void {
    while (true) {
      if (this.at(TK.AtIntrinsic)) { this.advance(); }
      else if (this.at(TK.AtPreamble)) { this.advance(); }
      else if (this.at(TK.AtKeep)) { this.advance(); }
      else if (this.at(TK.AtBuiltin)) { this.advance(); }
      else break;
    }
  }

  private rejectAnnsCount(count: number, what: string, span: Span): void {
    if (count > 0) this.failAt(span, `annotations have no effect on ${what}`, Codes.BadAnnotation);
  }

  // #endregion

  // #region Top-level declarations

  parseProgram(): void {
    while (!this.at(TK.EOF)) this.parseTopLevel();
  }

  private parseFreeFuncDecl(): void {
    this.parseMods();
    this.try_(TK.Entry);
    this.try_(TK.Throws);
    const ret = this.parseOptionalReturnType();
    if (ret && this.at(TK.LBrace))
      this.fail(`expected 'func', found '{' -- did you forget 'process' before it?`, Codes.BadDeclHeader);
    this.expect(TK.Func);
    const name = this.expect(TK.Ident).value;
    this.parseGenericParamList();
    this.expect(TK.LParen); this.parseParamList(); this.expect(TK.RParen);
    if (this.at(TK.Arrow)) this.fail(`'${name}': return type goes before 'func', not after the parameter list`, Codes.BadDeclHeader);
    this.parseMethodBody();
  }

  private parseGenericParamList(): void {
    if (!this.at(TK.LBrack)) return;
    this.advance();
    this.expectBareGenericParam();
    while (this.try_(TK.Comma)) this.expectBareGenericParam();
    this.expect(TK.RBrack);
  }

  private parseTopLevel(): void {
    if (this.at(TK.Import)) { this.parseImport(); return; }
    if (this.at(TK.AtEnvironment)) { this.advance(); return; }
    const s = this.cur.span.start;
    let annCount = 0;
    while (this.at(TK.AtIntrinsic) || this.at(TK.AtPreamble) || this.at(TK.AtKeep) || this.at(TK.AtBuiltin)) {
      this.advance();
      annCount++;
    }
    if (this.at(TK.NativeContent)) { this.advance(); return; }
    if (this.at(TK.NativeTypeDecl)) { this.parseNativeType(); return; }

    if (this.at(TK.Enum)) { this.rejectAnnsCount(annCount, 'an enum', this.to(s)); this.parseEnumDecl(); return; }
    if (this.at(TK.Union)) { this.rejectAnnsCount(annCount, 'a union', this.to(s)); this.parseUnionDecl(); return; }
    if (this.at(TK.Class)) { this.parseClassDecl(); return; }
    if (this.at(TK.Module)) { this.parseModuleDecl(); return; }
    if (this.at(TK.Kernel)) { this.rejectAnnsCount(annCount, 'kernel', this.to(s)); this.parseContextDecl(); return; }
    if (this.at(TK.User)) { this.rejectAnnsCount(annCount, 'user', this.to(s)); this.parseContextDecl(); return; }
    if (this.at(TK.Process) || this.at(TK.Foreground) || this.at(TK.Background)) {
      this.rejectAnnsCount(annCount, 'a process', this.to(s));
      this.parseProcessDeclTop();
      return;
    }
    if (this.at(TK.AtExtern)) { this.parseExternDecl(); return; }
    this.parseFreeFuncDecl();
  }

  private parseImport(): void {
    this.expect(TK.Import);
    if (this.at(TK.StrLit)) { this.advance(); this.expect(TK.Semi); return; }
    this.expect(TK.Ident);
    this.expect(TK.Semi);
  }

  private parseNativeType(): void {
    this.advance();
  }

  private parseExternDecl(): void {
    this.advance(); // @extern
    this.parseOptionalReturnType();
    this.expect(TK.Func);
    const name = this.expect(TK.Ident).value;
    this.expect(TK.LParen); this.parseParamList(); this.expect(TK.RParen);
    if (this.at(TK.Arrow)) this.fail(`'${name}': return type goes before 'func', not after the parameter list`, Codes.BadDeclHeader);
    this.expect(TK.Semi);
  }

  private parseContextDecl(): void {
    this.advance();
    this.expect(TK.LBrace);
    while (!this.at(TK.RBrace) && !this.at(TK.EOF)) this.parseContextItem();
    this.expect(TK.RBrace);
  }

  private parseContextItem(): void {
    if (this.at(TK.Kernel) || this.at(TK.User)) this.fail('contexts cannot be nested', Codes.InvalidNesting);
    const s = this.cur.span.start;
    let annCount = 0;
    while (this.at(TK.AtIntrinsic) || this.at(TK.AtPreamble) || this.at(TK.AtKeep) || this.at(TK.AtBuiltin)) {
      this.advance();
      annCount++;
    }
    if (this.at(TK.NativeContent)) { this.advance(); return; }
    if (this.at(TK.NativeTypeDecl)) { this.parseNativeType(); return; }
    if (this.at(TK.AtExtern)) { this.parseExternDecl(); return; }
    if (this.at(TK.Enum)) { this.rejectAnnsCount(annCount, 'an enum', this.to(s)); this.parseEnumDecl(); return; }
    if (this.at(TK.Union)) { this.rejectAnnsCount(annCount, 'a union', this.to(s)); this.parseUnionDecl(); return; }
    if (this.at(TK.Class)) { this.parseClassDecl(); return; }
    if (this.at(TK.Module)) { this.parseModuleDecl(); return; }
    if (this.at(TK.Process) || this.at(TK.Foreground) || this.at(TK.Background)) {
      this.rejectAnnsCount(annCount, 'a process', this.to(s));
      this.parseProcessDeclTop();
      return;
    }
    this.parseFreeFuncDecl();
  }

  // #endregion

  // #region Class and module

  private parseClassDecl(): void {
    this.expect(TK.Class);
    this.parseSimpleTypeName();
    if (this.at(TK.LBrack)) {
      this.advance();
      this.expectBareGenericParam();
      while (this.try_(TK.Comma)) this.expectBareGenericParam();
      this.expect(TK.RBrack);
    }
    this.expect(TK.LBrace);
    while (!this.at(TK.RBrace) && !this.at(TK.EOF)) this.parseClassMember();
    this.expect(TK.RBrace);
  }

  private expectBareGenericParam(): string {
    if (!this.at(TK.Ident)) this.fail(`generic parameter must be a plain name, found ${this.found()}`, Codes.BadDeclHeader);
    const tok = this.advance().value;
    if (this.at(TK.LBrack)) this.fail(`generic parameter '${tok}' cannot itself be generic`, Codes.BadDeclHeader);
    return tok;
  }

  private parseModuleDecl(): void {
    this.expect(TK.Module);
    this.parseSimpleTypeName();
    this.expect(TK.LBrace);
    while (!this.at(TK.RBrace) && !this.at(TK.EOF)) this.parseClassMember();
    this.expect(TK.RBrace);
  }

  // #endregion

  // #region Enum and union

  private parseEnumDecl(): void {
    this.expect(TK.Enum);
    this.expect(TK.Ident);
    this.expect(TK.LBrace);
    if (!this.at(TK.RBrace) && !this.at(TK.EOF)) {
      this.expect(TK.Ident);
      if (this.try_(TK.Eq)) this.parseExpr();
      while (this.try_(TK.Comma)) {
        if (this.at(TK.RBrace)) this.fail("trailing comma not allowed after the last enum member; remove it", Codes.TrailingComma);
        this.expect(TK.Ident);
        if (this.try_(TK.Eq)) this.parseExpr();
      }
    }
    this.expect(TK.RBrace);
  }

  private parseUnionDecl(): void {
    this.expect(TK.Union);
    this.expect(TK.Ident);
    this.expect(TK.LBrace);
    if (!this.at(TK.RBrace) && !this.at(TK.EOF)) {
      this.expect(TK.Ident);
      if (this.at(TK.LParen)) this.parseUnionFieldList();
      while (this.try_(TK.Comma)) {
        if (this.at(TK.RBrace)) this.fail("trailing comma not allowed after the last union variant; remove it", Codes.TrailingComma);
        this.expect(TK.Ident);
        if (this.at(TK.LParen)) this.parseUnionFieldList();
      }
    }
    this.expect(TK.RBrace);
  }

  private parseUnionFieldList(): void {
    this.advance(); // opening (
    if (this.at(TK.RParen)) { this.advance(); return; }
    this.parseParam();
    while (this.try_(TK.Comma)) {
      if (this.at(TK.RParen)) this.fail("trailing comma not allowed after the last field; remove it", Codes.TrailingComma);
      this.parseParam();
    }
    this.expect(TK.RParen);
  }

  // #endregion

  // #region Type specs

  private parseTypeName(): void {
    this.enterDepth();
    try { this.parseTypeNameInner(); } finally { this.exitDepth(); }
  }

  private parseTypeNameInner(): void {
    const name = this.parseSimpleTypeName();
    if (!this.at(TK.LBrack)) return;
    this.advance();
    this.parseTypeName();
    while (this.try_(TK.Comma)) this.parseTypeName();
    if (!this.at(TK.RBrack)) this.fail(`invalid type argument in '${name}[...]', found ${this.found()}`);
    this.expect(TK.RBrack);
  }

  private parseSimpleTypeName(): string {
    if (this.at(TK.Ident)) return this.advance().value;
    if (this.isPrim(this.cur.kind)) return this.primName(this.advance());
    this.fail(`expected a type name, found ${this.found()}`);
  }

  private parseTypeSpec(): void {
    this.enterDepth();
    try { this.parseTypeSpecInner(); } finally { this.exitDepth(); }
  }

  private parseTypeSpecInner(): void {
    if (this.at(TK.LBrack) && this.peek().kind === TK.IntLit && this.peek(2).kind === TK.RBrack) {
      this.advance();
      this.advance();
      this.expect(TK.RBrack);
      this.parseTypeSpec();
      return;
    }
    if (this.at(TK.Func)) { this.parseFuncTypeSpec(); return; }
    this.parseTypeName();
    while (this.atP('*')) this.advance();
  }

  private parseFuncTypeSpec(): void {
    this.expect(TK.Func);
    this.expect(TK.LParen);
    if (!this.at(TK.RParen)) {
      this.parseTypeSpec();
      while (this.try_(TK.Comma)) this.parseTypeSpec();
    }
    this.expect(TK.RParen);
    this.expect(TK.Arrow);
    this.parseTypeSpec();
    if (this.atP('*')) this.fail('pointer to a function type is not supported; use the function type directly', Codes.BadDeclHeader);
  }

  private isPrim(k: TK): boolean {
    return PRIM_KINDS.has(k);
  }

  private primName(t: Token): string {
    switch (t.kind) {
      case TK.TBool: return 'bool';
      case TK.TInt: return 'int';
      case TK.TChar: return 'char';
      case TK.TFloat: return 'float';
      case TK.TDouble: return 'double';
      case TK.TShort: return 'short';
      case TK.TVoid: return 'void';
      default: return t.value;
    }
  }

  // #endregion

  // #region Class members

  private parseClassMember(): void {
    if (this.at(TK.Class) || this.at(TK.Module)) this.fail('classes and modules cannot be nested', Codes.InvalidNesting);
    if (this.at(TK.Kernel) || this.at(TK.User)) this.fail('context blocks cannot appear inside a class', Codes.InvalidNesting);

    if (this.at(TK.Fields)) { this.advance(); return; }

    let annCount = 0;
    while (this.at(TK.AtIntrinsic) || this.at(TK.AtPreamble) || this.at(TK.AtKeep) || this.at(TK.AtBuiltin)) {
      this.advance();
      annCount++;
    }
    const mods = this.parseMods();
    const isEntry = this.try_(TK.Entry);
    const isThrow = this.try_(TK.Throws);

    if (this.at(TK.Operator)) {
      if (annCount > 0) this.fail('annotations have no effect on an operator', Codes.BadAnnotation);
      if (isEntry) this.fail("'entry' has no meaning on an operator", Codes.BadDeclHeader);
      if (isThrow) this.fail("'throws' has no meaning on an operator", Codes.BadDeclHeader);
      if ((mods & Modifiers.Static) !== 0) this.fail("'static' has no meaning on an operator", Codes.BadDeclHeader);
      this.advance();
      if (!(this.at(TK.Func) && this.peek().kind !== TK.LParen)) this.parseTypeSpec();
      this.expect(TK.Func);
      const op = this.parseOperatorSymbol();
      this.expect(TK.LParen); this.parseParamList(); this.expect(TK.RParen);
      if (this.at(TK.Arrow)) this.fail(`'${op}': return type goes after 'operator', not after the parameter list`, Codes.BadDeclHeader);
      this.parseMethodBody();
      return;
    }

    if (this.looksLikeMethod()) {
      if (isEntry) this.fail("'entry' has no meaning on a class method", Codes.BadDeclHeader);
      this.parseOptionalReturnType();
      this.expect(TK.Func);
      const name = this.expect(TK.Ident).value;
      this.expect(TK.LParen); this.parseParamList(); this.expect(TK.RParen);
      if (this.at(TK.Arrow)) this.fail(`'${name}': return type goes before 'func', not after the parameter list`, Codes.BadDeclHeader);
      this.parseMethodBody();
      return;
    }

    if (isEntry) this.fail("'entry' has no meaning on a field", Codes.BadDeclHeader);
    if (isThrow) this.fail("'throws' has no meaning on a field", Codes.BadDeclHeader);
    if (annCount > 0) this.fail('annotations have no effect on a field', Codes.BadAnnotation);
    if ((mods & Modifiers.Static) !== 0) this.fail("'static' has no meaning on a field", Codes.BadDeclHeader);

    if (this.at(TK.Ident) && this.peek().kind === TK.Eq) {
      this.advance();
    } else {
      this.parseTypeSpec();
      this.expect(TK.Ident);
    }
    if (this.try_(TK.Eq)) this.parseExpr();
    this.expect(TK.Semi);
  }

  private parseOperatorSymbol(): string {
    if (this.atP('+') || this.atP('-') || this.atP('*') || this.atP('/') || this.atP('<') || this.atP('>')) return this.advance().value;
    if (this.at(TK.EqEq) || this.at(TK.NotEq) || this.at(TK.LtEq) || this.at(TK.GtEq)) return this.advance().value;
    if (this.atP('&') || this.atP('|') || this.atP('^') || this.at(TK.Shl) || this.at(TK.Shr)) return this.advance().value;
    if (this.atP('!') || this.atP('~')) return this.advance().value;
    if (this.at(TK.Inc) || this.at(TK.Dec)) return this.advance().value;
    if (this.at(TK.LBrack)) { this.advance(); this.expect(TK.RBrack); return this.try_(TK.Eq) ? '[]=' : '[]'; }
    if (this.at(TK.As)) { this.advance(); return 'as'; }
    this.fail(`expected an operator symbol, found ${this.found()}`);
  }

  private looksLikeMethod(): boolean {
    if (this.at(TK.Func) && this.peek().kind === TK.Ident) return true;
    const n = this.skipTypeSpec(0);
    return n >= 0 && this.peek(n).kind === TK.Func;
  }

  private parseOptionalReturnType(): boolean {
    if (this.at(TK.Func) && this.peek().kind === TK.Ident) return false;
    this.parseTypeSpec();
    return true;
  }

  private parseMethodBody(): void {
    if (this.at(TK.NativeContent)) { this.advance(); return; }
    this.parseBlock();
  }

  private parseMods(): number {
    let mods = Modifiers.None;
    while (true) {
      let m: number = Modifiers.None;
      switch (this.cur.kind) {
        case TK.Static: m = Modifiers.Static; break;
        case TK.Public: m = Modifiers.Public; break;
        case TK.Private: m = Modifiers.Private; break;
      }
      if (m === Modifiers.None) break;
      if ((mods & m) !== 0) this.fail(`duplicate modifier '${this.cur.value}'`, Codes.ConflictingModifiers);
      mods |= m;
      this.advance();
    }
    if ((mods & Modifiers.Public) !== 0 && (mods & Modifiers.Private) !== 0)
      this.fail("'public' and 'private' cannot be combined on one declaration", Codes.ConflictingModifiers);
    return mods;
  }

  // #endregion


  // TODO: parse process/thread/class/enum decls, statements, and expressions
}
