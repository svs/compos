module
public import Lynx
public import Elixir.Compos.Core.Itree
public import Elixir.Compos.ItreeLawsTest
public import Lynx.Modules.Erlang.erlang

@[expose] public section

open Lynx
open Lynx.Except
open Erlang.erlang
open Elixir.Compos.Core.Itree

namespace Elixir.Compos.ItreeLawsTest

inductive Shape : Term → Type where
  | nil : Shape (.atom "nil")
  | node (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r) :
      Shape (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])

theorem nesting_integer (n : Int) : (Term.integer n).nesting = 0 := by
  rw [Term.nesting.eq_def]

theorem nestingList_ge (x : Term) (xs : List Term) (hx : x ∈ xs) :
    x.nesting ≤ Term.nestingList xs := by
  induction xs with
  | nil => cases hx
  | cons y ys ih =>
    rw [List.mem_cons] at hx
    rcases hx with rfl | hx
    · rw [Term.nestingList.eq_2]
      omega
    · rw [Term.nestingList.eq_2]
      exact Nat.le_trans (ih hx) (Nat.le_max_right _ _)

theorem nesting_lt_tuple (xs : List Term) (x : Term) (hx : x ∈ xs) :
    x.nesting < (Term.tuple ⟨xs⟩).nesting := by
  have eq : (Term.tuple ⟨xs⟩).nesting = Term.nestingList xs + 1 := by
    rw [Term.nesting.eq_def]
  rw [eq]
  exact Nat.lt_succ_of_le (nestingList_ge x xs hx)

theorem shift_nil (k : Int) : «shift/2» (.atom "nil") (.integer k) = .ok (.atom "nil") := by
  rw [«shift/2».eq_def]
  rfl

theorem shift_zero (t : Term) : «shift/2» t (.integer 0) = .ok t := by
  rw [«shift/2».eq_def]
  cases t with
  | atom name =>
    by_cases name = "nil" <;> simp_all
  | _ => rfl

theorem shift_node (b e off lim sz : Int) (d l r : Term) (k : Int) (hk : k ≠ 0) :
    «shift/2»
        (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.integer k) =
      .ok (.tuple #[.integer b, .integer e, d, .integer (off + k), .integer lim, .integer sz, l, r]) := by
  rw [«shift/2».eq_def]
  simp [hk, «+/2_integers»]

theorem shift_shape {t : Term} (s : Shape t) (k : Int) :
    ∃ v, «shift/2» t (.integer k) = .ok v ∧ Nonempty (Shape v) := by
  cases s with
  | nil =>
    exact ⟨.atom "nil", shift_nil k, ⟨.nil⟩⟩
  | node b e off lim sz d l r hl hr =>
    by_cases hk : k = 0
    · subst hk
      exact ⟨_, shift_zero _, ⟨.node b e off lim sz d l r hl hr⟩⟩
    · exact ⟨_, shift_node b e off lim sz d l r k hk,
        ⟨.node b e (off + k) lim sz d l r hl hr⟩⟩

theorem ig_nil (p n : Int) (ra : Term) :
    «ig/4» (.atom "nil") (.integer p) (.integer n) ra = .ok (.atom "nil") := by
  rw [«ig/4».eq_def]
  rfl

theorem norm_zero (b e lim sz : Int) (d l r : Term) :
    «norm/1» (.tuple #[.integer b, .integer e, d, .integer 0, .integer lim, .integer sz, l, r]) =
      .ok (.tuple #[.integer b, .integer e, d, .integer 0, .integer lim, .integer sz, l, r]) := by
  rw [«norm/1».eq_def]
  rfl

theorem ig_below (b e off lim sz : Int) (d l r : Term) (p n : Int) (ra : Term)
    (h : lim + off < p) :
    «ig/4» (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.integer p) (.integer n) ra =
      .ok (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) := by
  rw [«ig/4».eq_def]
  simp [«+/2_integers», «</2_integers», h]

theorem lim_nil : «lim_of/1» (.atom "nil") = .ok (.integer (-1)) := by
  rw [«lim_of/1».eq_def]
  rfl

theorem lim_node (b e off lim sz : Int) (d l r : Term) :
    «lim_of/1» (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
      .ok (.integer (lim + off)) := by
  rw [«lim_of/1».eq_def]
  simp

theorem size_nil : Elixir.Compos.Core.Itree.«size/1» (.atom "nil") = .ok (.integer 0) := by
  rw [Elixir.Compos.Core.Itree.«size/1».eq_def]
  rfl

theorem size_node (b e off lim sz : Int) (d l r : Term) :
    Elixir.Compos.Core.Itree.«size/1»
        (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
      .ok (.integer sz) := by
  rw [Elixir.Compos.Core.Itree.«size/1».eq_def]
  rfl

theorem max_int (a b : Int) :
    «max/2» (.integer a) (.integer b) = .ok (.integer (max a b)) := by
  simp [«max/2», Term.compare_integers, Int.compare_eq_ite_lt]
  by_cases hlt : a < b <;> by_cases heq : a = b <;> simp [hlt, heq]
  · have hle : a ≤ b := by omega
    exact (Int.max_eq_right hle).symm
  · have hlt2 : b < a := by omega
    simp [hlt2]
    have hle : b ≤ a := by omega
    exact (Int.max_eq_left hle).symm

theorem nestingList_int (n : Int) (xs : List Term) :
    Term.nestingList (.integer n :: xs) = Term.nestingList xs := by
  rw [Term.nestingList.eq_2, nesting_integer]
  exact Nat.max_eq_right (Nat.zero_le _)

theorem nesting_fields (b e off lim sz : Int) (d l r : Term) :
    (Term.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]).nesting =
      1 + max d.nesting (max l.nesting r.nesting) := by
  have eq :
      (Term.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]).nesting =
        Term.nestingList [.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r] + 1 := by
    rw [Term.nesting.eq_def]
  rw [eq, nestingList_int, nestingList_int]
  rw [Term.nestingList.eq_2, nestingList_int, nestingList_int, nestingList_int]
  rw [Term.nestingList.eq_2, Term.nestingList.eq_2, Term.nestingList.eq_1]
  omega

theorem nesting_left (b e off lim sz : Int) (d l r : Term) :
    l.nesting <
      (Term.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]).nesting := by
  rw [nesting_fields]
  omega

theorem nesting_right (b e off lim sz : Int) (d l r : Term) :
    r.nesting <
      (Term.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]).nesting := by
  rw [nesting_fields]
  omega

def limVal : (t : Term) → Shape t → Int
  | _, .nil => -1
  | _, .node _ _ off lim _ _ _ _ _ _ => lim + off

def sizeVal : (t : Term) → Shape t → Int
  | _, .nil => 0
  | _, .node _ _ _ _ sz _ _ _ _ _ => sz

theorem lim_spec {t : Term} (s : Shape t) : «lim_of/1» t = .ok (.integer (limVal t s)) := by
  cases s with
  | nil => simp [lim_nil, limVal]
  | node b e off lim sz d l r hl hr => simp [lim_node, limVal]

theorem size_spec {t : Term} (s : Shape t) :
    Elixir.Compos.Core.Itree.«size/1» t = .ok (.integer (sizeVal t s)) := by
  cases s with
  | nil => simp [size_nil, sizeVal]
  | node b e off lim sz d l r hl hr => simp [size_node, sizeVal]

theorem node_spec (b e : Int) (d l r : Term) (hl : Shape l) (hr : Shape r) :
    «node/5» (.integer b) (.integer e) d l r =
      .ok (.tuple #[.integer b, .integer e, d, .integer 0,
        .integer (max e (max (limVal l hl) (limVal r hr))),
        .integer (sizeVal l hl + sizeVal r hr + 1), l, r]) := by
  simp [«node/5», lim_spec hl, lim_spec hr, size_spec hl, size_spec hr, max_int, «+/2_integers»]

theorem shift_nesting {t : Term} (s : Shape t) (k : Int) (v : Term)
    (hv : «shift/2» t (.integer k) = .ok v) : v.nesting ≤ t.nesting := by
  cases s with
  | nil =>
    rw [shift_nil] at hv
    cases hv
    rw [Term.nesting.eq_def]
    omega
  | node b e off lim sz d l r _ _ =>
    by_cases hk : k = 0
    · subst hk
      rw [shift_zero] at hv
      cases hv
      exact Nat.le_refl _
    · rw [shift_node b e off lim sz d l r k hk] at hv
      cases hv
      rw [nesting_fields, nesting_fields]
      exact Nat.le_refl _

theorem size_shift {t : Term} (s : Shape t) (k : Int) (v : Term) (sv : Shape v)
    (hv : «shift/2» t (.integer k) = .ok v) : sizeVal v sv = sizeVal t s := by
  cases s with
  | nil =>
    rw [shift_nil] at hv
    cases hv
    cases sv with
    | nil => rfl
  | node b e off lim sz d l r hl hr =>
    by_cases hk : k = 0
    · subst hk
      rw [shift_zero] at hv
      cases hv
      cases sv with
      | node => rfl
    · rw [shift_node b e off lim sz d l r k hk] at hv
      cases hv
      cases sv with
      | node => rfl

theorem norm_node (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r) :
    ∃ l' r', ∃ (_hl' : Shape l') (_hr' : Shape r'),
      «norm/1» (Term.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
        .ok (Term.tuple #[.integer (b + off), .integer (e + off), d, .integer 0,
          .integer (lim + off), .integer sz, l', r']) ∧
      l'.nesting ≤ l.nesting ∧ r'.nesting ≤ r.nesting ∧
        sizeVal l' _hl' = sizeVal l hl ∧ sizeVal r' _hr' = sizeVal r hr := by
  by_cases hoff : off = 0
  · subst hoff
    refine ⟨l, r, hl, hr, ?_, Nat.le_refl _, Nat.le_refl _, rfl, rfl⟩
    simp [Int.add_zero, norm_zero]
  · obtain ⟨l', hls, ⟨hl'⟩⟩ := shift_shape hl off
    obtain ⟨r', hrs, ⟨hr'⟩⟩ := shift_shape hr off
    refine ⟨l', r', hl', hr', ?_, shift_nesting hl off l' hls, shift_nesting hr off r' hrs,
      size_shift hl off l' hl' hls, size_shift hr off r' hr' hrs⟩
    rw [«norm/1».eq_def]
    simp [hoff, «+/2_integers», hls, hrs]

def endChoice (flag : Term) (e0 n : Int) : Except Exception Term :=
  match
      if Term.compareExact (flag.fuel (Term.atom "false")) flag (Term.atom "false") = Ordering.eq then
        Term.atom "true"
      else
        if Term.compareExact (flag.fuel (Term.atom "nil")) flag (Term.atom "nil") = Ordering.eq then
          Term.atom "true"
        else Term.atom "false" with
    | .atom "true" => Except.ok (Term.integer e0)
    | _ => Except.ok (Term.integer (e0 + n))

theorem endChoice_true (e0 n : Int) :
    endChoice (Term.atom "true") e0 n = Except.ok (Term.integer (e0 + n)) := by
  simp [endChoice, Term.compareExact_atoms]

theorem endChoice_false (e0 n : Int) :
    endChoice (Term.atom "false") e0 n = Except.ok (Term.integer e0) := by
  simp [endChoice]

theorem pack (b2 e2 : Int) (d lv rv : Term) (slv : Shape lv) (srv : Shape rv) :
    ∃ v, «node/5» (Term.integer b2) (Term.integer e2) d lv rv = Except.ok v ∧ Nonempty (Shape v) := by
  refine ⟨Term.tuple #[Term.integer b2, Term.integer e2, d, Term.integer 0,
      Term.integer (max e2 (max (limVal lv slv) (limVal rv srv))),
      Term.integer (sizeVal lv slv + sizeVal rv srv + 1), lv, rv], ?_, ?_⟩
  · exact node_spec b2 e2 d lv rv slv srv
  · exact ⟨.node b2 e2 0 (max e2 (max (limVal lv slv) (limVal rv srv)))
      (sizeVal lv slv + sizeVal rv srv + 1) d lv rv slv srv⟩

theorem touch_node (b2 e0 n : Int) (d lv rv : Term) (slv : Shape lv) (srv : Shape rv)
    (p e b off : Int) (ra : Term) (hra : ra = Term.atom "true" ∨ ra = Term.atom "false") :
    ∃ v,
      ((if p < e + off then Except.ok (Term.atom "true")
        else
          if e + off = p then
            orElse (Except.ok ra)
              (Except.ok (if b + off = p then Term.atom "true" else Term.atom "false")) true
          else Except.ok (Term.atom "false")) >>= fun flag =>
        endChoice flag e0 n >>= fun chosen =>
          «node/5» (Term.integer b2) chosen d lv rv) =
        Except.ok v ∧ Nonempty (Shape v) := by
  rcases hra with rfl | rfl <;>
    by_cases hlt : p < e + off <;> by_cases heq : e + off = p <;> by_cases hp : b + off = p <;>
      simp [hlt, heq, hp, orElse_true, orElse_false, endChoice_true, endChoice_false] <;>
      first
        | exact pack b2 (e0 + n) d lv rv slv srv
        | exact pack b2 e0 d lv rv slv srv

theorem ig_returns (t : Term) (s : Shape t) (p n : Int) (ra : Term)
    (hra : ra = .atom "true" ∨ ra = .atom "false") :
    ∃ v, «ig/4» t (.integer p) (.integer n) ra = .ok v ∧ Nonempty (Shape v) := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t s p n ra with
  | ind fuel ih =>
    cases s with
    | nil =>
      exact ⟨.atom "nil", ig_nil p n ra, ⟨.nil⟩⟩
    | node b e off lim sz d l r hl hr =>
      by_cases hbelow : lim + off < p
      · exact ⟨_, ig_below b e off lim sz d l r p n ra hbelow,
          ⟨.node b e off lim sz d l r hl hr⟩⟩
      · obtain ⟨l', r', hl', hr', hnorm, hln, hrn⟩ := norm_node b e off lim sz d l r hl hr
        have lsmall : l'.nesting < fuel := by
          have hnest := nesting_left b e off lim sz d l r
          omega
        have rsmall : r'.nesting < fuel := by
          have hnest := nesting_right b e off lim sz d l r
          omega
        obtain ⟨lv, hlv, ⟨slv⟩⟩ := ih l'.nesting lsmall l' hl' p n ra hra rfl
        rw [«ig/4».eq_def]
        simp [«+/2_integers», «</2_integers», hbelow, hnorm, hlv]
        by_cases hb : p ≤ b + off
        · simp [hb]
          obtain ⟨rv, hrv, ⟨srv⟩⟩ := shift_shape hr' n
          simp [hrv]
          exact touch_node (b + off + n) (e + off) n d lv rv slv srv p e b off ra hra
        · simp [hb]
          obtain ⟨rv, hrv, ⟨srv⟩⟩ := ih r'.nesting rsmall r' hr' p n ra hra rfl
          simp [hrv]
          exact touch_node (b + off) (e + off) n d lv rv slv srv p e b off ra hra

theorem not_error (v : Term) :
    «/=/2» v (.atom "error") = .ok (.atom "true") ↔ v ≠ .atom "error" := by
  simp [«/=/2», Term.equal_eq_decide, Term.compare_eq_atom, Term.true]

abbrev check2 := _root_.Elixir.Compos.ItreeLawsTest.«check/2»

theorem check_empty (k : Int) : check2 (.tuple ⟨[]⟩) (.integer k) = .ok (.atom "error") := by
  rw [check2.eq_def]
  rfl

theorem check_bad : (ys : List Term) → (k : Int) → ys.length ≠ 8 →
    check2 (.tuple ⟨ys⟩) (.integer k) = .ok (.atom "error")
  | [], k, _ => check_empty k
  | [_], k, _ => by rw [check2.eq_def]; rfl
  | [_, _], k, _ => by rw [check2.eq_def]; rfl
  | [_, _, _], k, _ => by rw [check2.eq_def]; rfl
  | [_, _, _, _], k, _ => by rw [check2.eq_def]; rfl
  | [_, _, _, _, _], k, _ => by rw [check2.eq_def]; rfl
  | [_, _, _, _, _, _], k, _ => by rw [check2.eq_def]; rfl
  | [_, _, _, _, _, _, _], k, _ => by rw [check2.eq_def]; rfl
  | [_, _, _, _, _, _, _, _], _, h => by simp at h
  | _ :: _ :: _ :: _ :: _ :: _ :: _ :: _ :: _ :: _, k, _ => by rw [check2.eq_def]; rfl

theorem of_length_eight (ys : List Term) (h : ys.length = 8) :
    ∃ b e d off lim sz l r, ys = [b, e, d, off, lim, sz, l, r] := by
  match ys with
  | [b, e, d, off, lim, sz, l, r] => exact ⟨b, e, d, off, lim, sz, l, r, rfl⟩
  | [] => simp at h
  | [_] => simp at h
  | [_, _] => simp at h
  | [_, _, _] => simp at h
  | [_, _, _, _] => simp at h
  | [_, _, _, _, _] => simp at h
  | [_, _, _, _, _, _] => simp at h
  | [_, _, _, _, _, _, _] => simp at h
  | _ :: _ :: _ :: _ :: _ :: _ :: _ :: _ :: _ :: _ => simp at h

theorem shape_of_node (b e d off lim sz l r : Term) (k : Int) (v : Term)
    (h : check2 (.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩) (.integer k) = .ok v)
    (hne : v ≠ .atom "error")
    (ih : ∀ (t : Term) (k : Int) (v : Term),
      t.nesting < (Term.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩).nesting →
      check2 t (.integer k) = .ok v → v ≠ .atom "error" → Nonempty (Shape t)) :
    Nonempty (Shape (.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩)) := by
  unfold check2 at h
  rw [_root_.Elixir.Compos.ItreeLawsTest.«check/2».eq_def] at h
  cases b <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases e <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases off <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases lim <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases sz <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  simp [«is_integer/1», andAlso_true, «+/2_integers», pure_eq_ok] at h
  rename_i bi ei oi li si
  obtain ⟨lv, hlv, hrest⟩ := (bind_eq_ok _ _ _).1 h
  have lne : lv ≠ .atom "error" := by
    rintro rfl
    simp at hrest
    cases hrest
    exact absurd rfl hne
  have hsl : Nonempty (Shape l) :=
    ih l (k + oi) lv (nesting_left bi ei oi li si d l r) (by unfold check2; exact hlv) lne
  obtain ⟨sl⟩ := hsl
  cases lv with
  | tuple lxs =>
    obtain ⟨lys⟩ := lxs
    match lys with
    | [lmin, lmax, llim, lsz] =>
      obtain ⟨rv, hrv, hrest2⟩ := (bind_eq_ok _ _ _).1 hrest
      have rne : rv ≠ .atom "error" := by
        rintro rfl
        simp at hrest2
        cases hrest2
        exact absurd rfl hne
      have hsr : Nonempty (Shape r) :=
        ih r (k + oi) rv (nesting_right bi ei oi li si d l r) (by unfold check2; exact hrv) rne
      obtain ⟨sr⟩ := hsr
      exact ⟨.node bi ei oi li si d l r sl sr⟩
    | [] => simp at hrest
    | [_] => simp at hrest
    | [_, _] => simp at hrest
    | [_, _, _] => simp at hrest
    | _ :: _ :: _ :: _ :: _ :: _ => simp at hrest
  | _ =>
    simp at hrest

theorem shape_of_check (t : Term) (k : Int) (v : Term)
    (h : _root_.Elixir.Compos.ItreeLawsTest.«check/2» t (.integer k) = .ok v)
    (hne : v ≠ .atom "error") : Nonempty (Shape t) := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t k v with
  | ind fuel ih =>
    cases t with
    | atom name =>
      rw [_root_.Elixir.Compos.ItreeLawsTest.«check/2».eq_def] at h
      by_cases hnil : name = "nil"
      · subst hnil
        exact ⟨.nil⟩
      · simp [hnil] at h
        cases h
        exact absurd rfl hne
    | tuple xs =>
      obtain ⟨ys⟩ := xs
      by_cases h8 : ys.length = 8
      · obtain ⟨b, e, d, off, lim, sz, l, r, rfl⟩ := of_length_eight ys h8
        refine shape_of_node b e d off lim sz l r k v h hne ?_
        intro t k v hsmall hcheck hnev
        exact ih t.nesting (by omega) t k v (by unfold check2 at hcheck; exact hcheck) hnev rfl
      · have herr := check_bad ys k h8
        unfold check2 at herr
        rw [herr] at h
        cases h
        exact absurd rfl hne
    | _ =>
      rw [_root_.Elixir.Compos.ItreeLawsTest.«check/2».eq_def] at h
      simp at h
      cases h
      exact absurd rfl hne

theorem tree_shape (t : Term) (h : _root_.Elixir.Compos.ItreeLawsTest.«tree?/1» t = .ok (.atom "true")) :
    Nonempty (Shape t) := by
  simp [_root_.Elixir.Compos.ItreeLawsTest.«tree?/1»] at h
  obtain ⟨v, hv, hneq⟩ := (bind_eq_ok _ _ _).1 h
  exact shape_of_check t 0 v hv ((not_error v).1 hneq)

theorem gap_returns (t : Term) (s : Shape t) (p n : Int) (ra : Term)
    (hra : ra = .atom "true" ∨ ra = .atom "false") :
    ∃ v, «insert_gap/4» t (.integer p) (.integer n) ra = .ok v := by
  rw [«insert_gap/4».eq_def]
  by_cases hn : n = 0
  · subst hn
    exact ⟨t, by simp [pure_eq_ok]⟩
  · obtain ⟨v, hv, _⟩ := ig_returns t s p n ra hra
    simp [hn, hv]

def ranges : (t : Term) → Shape t → Int → List Term
  | _, .nil, _ => []
  | _, .node b e off _ _ d l r hl hr, k =>
    let k := k + off
    ranges l hl k ++ [Term.tuple #[Term.integer (b + k), Term.integer (e + k), d]] ++ ranges r hr k

theorem walk_acc (t : Term) (s : Shape t) (k : Int) (acc : List Term) :
    «walk/3» t (.integer k) (Term.list acc) =
      .ok (Term.list (List.reverse (ranges t s k) ++ acc)) := by
  induction s generalizing k acc with
  | nil =>
    rw [«walk/3».eq_def]
    simp [ranges]
  | node b e off lim sz d l r hl hr ihl ihr =>
    rw [«walk/3».eq_def]
    simp [«+/2_integers», ranges]
    have hleft := ihl (k + off) acc
    simp [hleft]
    have hright := ihr (k + off)
      (Term.tuple #[.integer (b + (k + off)), .integer (e + (k + off)), d] ::
        (List.reverse (ranges l hl (k + off)) ++ acc))
    simp [hright]

theorem rev_list : (xs acc : List Term) →
    «rev/2» (Term.list xs) (Term.list acc) = .ok (Term.list (List.reverse xs ++ acc))
  | [], acc => by rw [«rev/2».eq_def]; simp
  | x :: xs, acc => by rw [«rev/2».eq_def]; simp [rev_list xs (x :: acc), List.reverse_cons]

theorem to_list_ranges (t : Term) (s : Shape t) :
    «to_list/1» t = .ok (Term.list (ranges t s 0)) := by
  rw [«to_list/1».eq_def]
  simp [walk_acc t s 0 [], «rev/1»]
  have hrev := rev_list ((ranges t s 0).reverse) []
  simp [List.append_nil, List.reverse_reverse] at hrev
  exact hrev

def begins : (t : Term) → Shape t → Int → List Int
  | _, .nil, _ => []
  | _, .node b _ off _ _ _ l r hl hr, k =>
    let k := k + off
    begins l hl k ++ [b + k] ++ begins r hr k

def ends : (t : Term) → Shape t → Int → List Int
  | _, .nil, _ => []
  | _, .node _ e off _ _ _ l r hl hr, k =>
    let k := k + off
    ends l hl k ++ [e + k] ++ ends r hr k

def minB : (t : Term) → Shape t → Int → Option Int
  | _, .nil, _ => none
  | _, .node b _ off _ _ _ l _ hl _, k =>
    let k := k + off
    match minB l hl k with
    | none => some (b + k)
    | some m => some m

def maxB : (t : Term) → Shape t → Int → Option Int
  | _, .nil, _ => none
  | _, .node b _ off _ _ _ _ r _ hr, k =>
    let k := k + off
    match maxB r hr k with
    | none => some (b + k)
    | some m => some m

def limAt : (t : Term) → Shape t → Int → Int
  | _, .nil, _ => -1
  | _, .node _ _ off lim _ _ _ _ _ _, k => lim + (k + off)

def optLe (bound : Int) : Option Int → Prop
  | none => True
  | some m => m ≤ bound

def optGe (bound : Int) : Option Int → Prop
  | none => True
  | some m => bound ≤ m

def Ordered : (t : Term) → Shape t → Int → Prop
  | _, .nil, _ => True
  | _, .node b e off lim _ _ l r hl hr, k =>
    let k := k + off
    b ≤ e ∧ e ≤ lim ∧
    optLe (b + k) (maxB l hl k) ∧ optGe (b + k) (minB r hr k) ∧
    limAt l hl k ≤ lim + k ∧ limAt r hr k ≤ lim + k ∧
    Ordered l hl k ∧ Ordered r hr k

def minTerm : Option Int → Term
  | none => .atom "nil"
  | some n => .integer n

def maxTerm : Option Int → Term
  | none => .atom "nil"
  | some n => .integer n

def minBOf {t : Term} : Shape t → Int → Option Int
  | .nil, _ => none
  | .node b _ off _ _ _ _ _ hl _, k =>
    match minBOf hl (k + off) with
    | none => some (b + (k + off))
    | some m => some m

def maxBOf {t : Term} : Shape t → Int → Option Int
  | .nil, _ => none
  | .node b _ off _ _ _ _ _ _ hr, k =>
    match maxBOf hr (k + off) with
    | none => some (b + (k + off))
    | some m => some m

def summary (t : Term) (s : Shape t) (k : Int) : Term :=
  match s with
  | .nil => .tuple #[.atom "nil", .atom "nil", .integer (-1), .integer 0]
  | .node b e off lim sz d l r hl hr =>
    .tuple #[minTerm (minBOf (.node b e off lim sz d l r hl hr) k),
      maxTerm (maxBOf (.node b e off lim sz d l r hl hr) k), .integer (lim + (k + off)),
      .integer sz]

theorem minBOf_node (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r) (k : Int) :
    ∃ m, minBOf (.node b e off lim sz d l r hl hr) k = some m := by
  unfold minBOf
  split
  · exact ⟨_, rfl⟩
  · exact ⟨_, rfl⟩

theorem maxBOf_node (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r) (k : Int) :
    ∃ m, maxBOf (.node b e off lim sz d l r hl hr) k = some m := by
  unfold maxBOf
  split
  · exact ⟨_, rfl⟩
  · exact ⟨_, rfl⟩

theorem minB_of {t : Term} (s : Shape t) (k : Int) : minB t s k = minBOf s k := by
  induction s generalizing k with
  | nil => simp [minB, minBOf]
  | node b e off lim sz d l r hl hr ihl _ =>
    simp [minB, minBOf, ihl (k + off)]

theorem maxB_of {t : Term} (s : Shape t) (k : Int) : maxB t s k = maxBOf s k := by
  induction s generalizing k with
  | nil => simp [maxB, maxBOf]
  | node b e off lim sz d l r hl hr _ ihr =>
    simp [maxB, maxBOf, ihr (k + off)]

theorem ends_le {t : Term} (s : Shape t) (k : Int) (ho : Ordered t s k) :
    ∀ x ∈ ends t s k, x ≤ limAt t s k := by
  induction s generalizing k with
  | nil => simp [ends]
  | node b e off lim sz d l r hl hr ihl ihr =>
    simp [Ordered, ends, limAt] at ho ⊢
    rintro x (hx | hx | hx)
    · have hxle := ihl (k + off) ho.2.2.2.2.2.2.1 x hx
      simp [limAt] at hxle
      omega
    · rw [hx]; omega
    · have hxle := ihr (k + off) ho.2.2.2.2.2.2.2 x hx
      simp [limAt] at hxle
      omega

theorem shift_ranges {t : Term} (s : Shape t) (k base : Int) :
    ∃ v, ∃ sv : Shape v, «shift/2» t (.integer k) = .ok v ∧
      ranges v sv base = ranges t s (base + k) := by
  cases s with
  | nil =>
    refine ⟨.atom "nil", .nil, shift_nil k, ?_⟩
    simp [ranges]
  | node b e off lim sz d l r hl hr =>
    by_cases hk : k = 0
    · subst hk
      refine ⟨_, .node b e off lim sz d l r hl hr, shift_zero _, ?_⟩
      simp [ranges]
    · refine ⟨_, .node b e (off + k) lim sz d l r hl hr, shift_node b e off lim sz d l r k hk, ?_⟩
      simp [ranges]
      have hbase : base + (off + k) = base + k + off := by omega
      simp [hbase]

theorem minB_empty {t : Term} (s : Shape t) (k : Int) :
    minB t s k = none → begins t s k = [] := by
  induction s generalizing k with
  | nil => intro _; simp [begins]
  | node b e off lim sz d l r hl hr _ _ =>
    intro h
    simp [minB] at h
    cases hmin : minB l hl (k + off) <;> simp [hmin] at h

theorem maxB_empty {t : Term} (s : Shape t) (k : Int) :
    maxB t s k = none → begins t s k = [] := by
  induction s generalizing k with
  | nil => intro _; simp [begins]
  | node b e off lim sz d l r hl hr _ _ =>
    intro h
    simp [maxB] at h
    cases hmax : maxB r hr (k + off) <;> simp [hmax] at h

theorem norm_ranges (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (base : Int) :
    ∃ v, ∃ sv : Shape v,
      «norm/1» (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
        .ok v ∧
      ranges v sv base =
        ranges (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
          (.node b e off lim sz d l r hl hr) base := by
  by_cases hoff : off = 0
  · subst hoff
    refine ⟨_, .node b e 0 lim sz d l r hl hr, norm_zero b e lim sz d l r, ?_⟩
    simp [ranges]
  · obtain ⟨l', sl', hls, hleq⟩ := shift_ranges hl off base
    obtain ⟨r', sr', hrs, hreq⟩ := shift_ranges hr off base
    refine ⟨.tuple #[.integer (b + off), .integer (e + off), d, .integer 0,
        .integer (lim + off), .integer sz, l', r'],
      .node (b + off) (e + off) 0 (lim + off) sz d l' r' sl' sr', ?_, ?_⟩
    · rw [«norm/1».eq_def]
      simp [hoff, «+/2_integers», hls, hrs]
    · simp [ranges, hleq, hreq, Int.add_zero]
      have hb : b + off + base = b + (base + off) := by omega
      have he : e + off + base = e + (base + off) := by omega
      simp [hb, he]

theorem begin_facts {t : Term} (s : Shape t) (k : Int) (ho : Ordered t s k) :
    (∀ x ∈ begins t s k, ∀ m, minB t s k = some m → m ≤ x) ∧
    (∀ x ∈ begins t s k, ∀ m, maxB t s k = some m → x ≤ m) ∧
    (∀ m, minB t s k = some m → m ∈ begins t s k) ∧
    (∀ m, maxB t s k = some m → m ∈ begins t s k) := by
  induction s generalizing k with
  | nil => simp [begins, minB, maxB]
  | node b e off lim sz d l r hl hr ihl ihr =>
    simp [Ordered] at ho
    rcases ho with ⟨_, _, hmaxl, hminr, _, _, hol, hor⟩
    obtain ⟨lge, lle, lminmem, _⟩ := ihl (k + off) hol
    obtain ⟨rge, rle, rminmem, rmaxmem⟩ := ihr (k + off) hor
    refine ⟨?ge, ?le, ?minmem, ?maxmem⟩
    · intro x hx m hm
      have hx' : x ∈ begins l hl (k + off) ∨ x = b + (k + off) ∨ x ∈ begins r hr (k + off) := by
        simpa [begins, List.mem_append, List.mem_singleton] using hx
      simp [minB] at hm
      cases hminl : minB l hl (k + off) <;> simp [hminl] at hm
      · cases hm
        rcases hx' with hx' | hx' | hx'
        · have hempty := minB_empty hl (k + off) hminl
          simp [hempty] at hx'
        · omega
        · cases hminrr : minB r hr (k + off) with
          | none =>
            have hempty := minB_empty hr (k + off) hminrr
            simp [hempty] at hx'
          | some mr =>
            have hge := rge x hx' mr hminrr
            simp [optGe, hminrr] at hminr
            omega
      · cases hm
        have hml : m ≤ b + (k + off) := by
          cases hmaxll : maxB l hl (k + off) with
          | none =>
            have hempty := maxB_empty hl (k + off) hmaxll
            have hmem := lminmem m hminl
            simp [hempty] at hmem
          | some mx =>
            have hmem := lminmem m hminl
            have hle := lle m hmem mx hmaxll
            simp [optLe, hmaxll] at hmaxl
            omega
        rcases hx' with hx' | hx' | hx'
        · exact lge x hx' m hminl
        · omega
        · cases hminrr : minB r hr (k + off) with
          | none =>
            have hempty := minB_empty hr (k + off) hminrr
            simp [hempty] at hx'
          | some mr =>
            have hge := rge x hx' mr hminrr
            simp [optGe, hminrr] at hminr
            omega
    · intro x hx m hm
      have hx' : x ∈ begins l hl (k + off) ∨ x = b + (k + off) ∨ x ∈ begins r hr (k + off) := by
        simpa [begins, List.mem_append, List.mem_singleton] using hx
      simp [maxB] at hm
      cases hmaxr : maxB r hr (k + off) <;> simp [hmaxr] at hm
      · cases hm
        rcases hx' with hx' | hx' | hx'
        · cases hmaxll : maxB l hl (k + off) with
          | none =>
            have hempty := maxB_empty hl (k + off) hmaxll
            simp [hempty] at hx'
          | some mx =>
            have hle := lle x hx' mx hmaxll
            simp [optLe, hmaxll] at hmaxl
            omega
        · omega
        · have hempty := maxB_empty hr (k + off) hmaxr
          simp [hempty] at hx'
      · cases hm
        have hbr : b + (k + off) ≤ m := by
          cases hminrr : minB r hr (k + off) with
          | none =>
            have hempty := minB_empty hr (k + off) hminrr
            have hmem := rmaxmem m hmaxr
            simp [hempty] at hmem
          | some mn =>
            have hmem := rminmem mn hminrr
            have hle := rle mn hmem m hmaxr
            simp [optGe, hminrr] at hminr
            omega
        rcases hx' with hx' | hx' | hx'
        · cases hmaxll : maxB l hl (k + off) with
          | none =>
            have hempty := maxB_empty hl (k + off) hmaxll
            simp [hempty] at hx'
          | some mx =>
            have hle := lle x hx' mx hmaxll
            simp [optLe, hmaxll] at hmaxl
            omega
        · omega
        · exact rle x hx' m hmaxr
    · intro m hm
      simp [minB] at hm
      cases hminl : minB l hl (k + off) <;> simp [hminl] at hm
      · cases hm
        simp [begins, List.mem_append]
      · cases hm
        have hmem := lminmem m hminl
        simp [begins, List.mem_append, hmem]
    · intro m hm
      simp [maxB] at hm
      cases hmaxr : maxB r hr (k + off) <;> simp [hmaxr] at hm
      · cases hm
        simp [begins, List.mem_append]
      · cases hm
        have hmem := rmaxmem m hmaxr
        simp [begins, List.mem_append, hmem]

theorem begins_le_lim {t : Term} (s : Shape t) (k : Int) (ho : Ordered t s k) :
    ∀ x ∈ begins t s k, x ≤ limAt t s k := by
  induction s generalizing k with
  | nil => simp [begins]
  | node b e off lim sz d l r hl hr ihl ihr =>
    simp [Ordered, limAt] at ho ⊢
    intro x hx
    have hx' : x ∈ begins l hl (k + off) ∨ x = b + (k + off) ∨ x ∈ begins r hr (k + off) := by
      simpa [begins, List.mem_append, List.mem_singleton] using hx
    rcases hx' with hx' | hx' | hx'
    · have hxle := ihl (k + off) ho.2.2.2.2.2.2.1 x hx'
      have hbound := ho.2.2.2.2.1
      simp [limAt] at hxle hbound
      omega
    · omega
    · have hxle := ihr (k + off) ho.2.2.2.2.2.2.2 x hx'
      have hbound := ho.2.2.2.2.2.1
      simp [limAt] at hxle hbound
      omega

theorem minB_some {t : Term} (s : Shape t) (k : Int) (h : begins t s k ≠ []) :
    ∃ m, minB t s k = some m := by
  cases s with
  | nil => simp [begins] at h
  | node b e off lim sz d l r hl hr =>
    simp [minB]
    cases minB l hl (k + off) <;> simp

theorem ends_ge {t : Term} (s : Shape t) (k : Int) (ho : Ordered t s k) :
    ∀ x ∈ ends t s k, ∀ m, minB t s k = some m → m ≤ x := by
  induction s generalizing k with
  | nil => simp [ends, minB]
  | node b e off lim sz d l r hl hr ihl ihr =>
    have hf := begin_facts (.node b e off lim sz d l r hl hr) k ho
    simp [Ordered] at ho
    obtain ⟨hbe, _, _, hminr, _, _, hol, hor⟩ := ho
    obtain ⟨_, _, lminmem, _⟩ := begin_facts hl (k + off) hol
    intro x hx m hm
    have hx' : x ∈ ends l hl (k + off) ∨ x = e + (k + off) ∨ x ∈ ends r hr (k + off) := by
      simpa [ends, List.mem_append, List.mem_singleton] using hx
    simp [minB] at hm
    cases hminl : minB l hl (k + off) <;> simp [hminl] at hm
    · cases hm
      rcases hx' with hx' | hx' | hx'
      · cases hl with
        | nil => simp [ends] at hx'
        | node b' e' off' lim' sz' d' l' r' hl' hr' =>
          have hempty := minB_empty (.node b' e' off' lim' sz' d' l' r' hl' hr') (k + off) hminl
          have hmem : b' + (k + off + off') ∈
              begins (.tuple #[.integer b', .integer e', d', .integer off', .integer lim',
                .integer sz', l', r'])
                (.node b' e' off' lim' sz' d' l' r' hl' hr') (k + off) := by
            simp [begins, List.mem_append, List.mem_singleton]
          simp [hempty] at hmem
      · omega
      · cases hminrr : minB r hr (k + off) with
        | none =>
          cases hr with
          | nil => simp [ends] at hx'
          | node b' e' off' lim' sz' d' l' r' hl' hr' =>
            have hempty := minB_empty (.node b' e' off' lim' sz' d' l' r' hl' hr') (k + off) hminrr
            have hmem : b' + (k + off + off') ∈
                begins (.tuple #[.integer b', .integer e', d', .integer off', .integer lim',
                  .integer sz', l', r'])
                  (.node b' e' off' lim' sz' d' l' r' hl' hr') (k + off) := by
              simp [begins, List.mem_append, List.mem_singleton]
            simp [hempty] at hmem
        | some mr =>
          have hge := ihr (k + off) hor x hx' mr hminrr
          simp [optGe, hminrr] at hminr
          omega
    · cases hm
      have hnode : minB _ (.node b e off lim sz d l r hl hr) k = some m := by
        simp [minB, hminl]
      have hbl : m ≤ b + (k + off) := by
        have hbmem : b + (k + off) ∈ begins _ (.node b e off lim sz d l r hl hr) k := by
          simp [begins, List.mem_append, List.mem_singleton]
        exact hf.1 (b + (k + off)) hbmem m hnode
      rcases hx' with hx' | hx' | hx'
      · exact ihl (k + off) hol x hx' m hminl
      · omega
      · cases hminrr : minB r hr (k + off) with
        | none =>
          cases hr with
          | nil => simp [ends] at hx'
          | node b' e' off' lim' sz' d' l' r' hl' hr' =>
            have hempty := minB_empty (.node b' e' off' lim' sz' d' l' r' hl' hr') (k + off) hminrr
            have hmem : b' + (k + off + off') ∈
                begins (.tuple #[.integer b', .integer e', d', .integer off', .integer lim',
                  .integer sz', l', r'])
                  (.node b' e' off' lim' sz' d' l' r' hl' hr') (k + off) := by
              simp [begins, List.mem_append, List.mem_singleton]
            simp [hempty] at hmem
        | some mr =>
          have hge := ihr (k + off) hor x hx' mr hminrr
          simp [optGe, hminrr] at hminr
          omega

def moveBegin (s p n : Int) : Int := if p ≤ s then s + n else s

def moveEnd (s e p n : Int) (rear : Bool) : Int :=
  if p < e ∨ (e = p ∧ (rear = true ∨ s = p)) then e + n else e

def spanOf : List Term → Option (Int × Int × Term)
  | [.integer s, .integer e, d] => some (s, e, d)
  | _ => none

def isSpan (x : Term) : Option (Int × Int × Term) :=
  match x with
  | .tuple arr => spanOf arr.toList
  | _ => none

def mapMove (p n : Int) (rear : Bool) : List Term → List Term
  | [] => []
  | x :: xs =>
    match isSpan x with
    | some (s, e, d) =>
      .tuple #[.integer (moveBegin s p n), .integer (moveEnd s e p n rear), d] :: mapMove p n rear xs
    | none => x :: mapMove p n rear xs

def addSpan (n : Int) : List Term → List Term
  | [] => []
  | x :: xs =>
    match isSpan x with
    | some (s, e, d) => .tuple #[.integer (s + n), .integer (e + n), d] :: addSpan n xs
    | none => x :: addSpan n xs

theorem mapMove_append (p n : Int) (rear : Bool) (xs ys : List Term) :
    mapMove p n rear (xs ++ ys) = mapMove p n rear xs ++ mapMove p n rear ys := by
  induction xs with
  | nil => simp [mapMove]
  | cons x xs ih =>
    simp only [List.cons_append]
    simp [mapMove, ih]
    cases isSpan x <;> simp

theorem addSpan_append (n : Int) (xs ys : List Term) :
    addSpan n (xs ++ ys) = addSpan n xs ++ addSpan n ys := by
  induction xs with
  | nil => simp [addSpan]
  | cons x xs ih =>
    simp only [List.cons_append]
    simp [addSpan, ih]
    cases isSpan x <;> simp

theorem ranges_base_add {t : Term} (s : Shape t) (base dk : Int) :
    ranges t s (base + dk) = addSpan dk (ranges t s base) := by
  induction s generalizing base with
  | nil => simp [ranges, addSpan]
  | node b e off lim sz d l r hl hr ihl ihr =>
    simp [ranges]
    have hbase : (base + dk) + off = base + off + dk := by omega
    rw [hbase]
    have hL := ihl (base + off)
    have hR := ihr (base + off)
    rw [hL, hR]
    rw [addSpan_append dk (ranges l hl (base + off))
      (Term.tuple #[Term.integer (b + (base + off)), Term.integer (e + (base + off)), d] ::
        ranges r hr (base + off))]
    simp [addSpan, isSpan, spanOf]
    have hb : b + (base + off + dk) = b + (base + off) + dk := by omega
    have he : e + (base + off + dk) = e + (base + off) + dk := by omega
    simp [hb, he]

theorem mapMove_still {t : Term} (s : Shape t) (k p n : Int) (rear : Bool) (ho : Ordered t s k)
    (hlim : limAt t s k < p) : mapMove p n rear (ranges t s k) = ranges t s k := by
  induction s generalizing k with
  | nil => simp [ranges, mapMove]
  | node b e off lim sz d l r hl hr ihl ihr =>
    simp [Ordered] at ho
    have hlimk : lim + (k + off) < p := by simp [limAt] at hlim; exact hlim
    have hleft : limAt l hl (k + off) < p := by
      have hbound := ho.2.2.2.2.1
      simp [limAt] at hbound
      simp [limAt]
      omega
    have hright : limAt r hr (k + off) < p := by
      have hbound := ho.2.2.2.2.2.1
      simp [limAt] at hbound
      simp [limAt]
      omega
    have hl := ihl (k + off) ho.2.2.2.2.2.2.1 hleft
    have hr := ihr (k + off) ho.2.2.2.2.2.2.2 hright
    have hs : ¬ p ≤ b + (k + off) := by
      have hbe := ho.1
      have helim := ho.2.1
      omega
    have hlt : ¬ p < e + (k + off) := by
      have helim := ho.2.1
      omega
    have hneq : e + (k + off) ≠ p := by
      have helim := ho.2.1
      omega
    simp [ranges, mapMove, mapMove_append, isSpan, spanOf, moveBegin, moveEnd, hl, hr, hs, hlt, hneq]

theorem mapMove_slide {t : Term} (s : Shape t) (k p n : Int) (rear : Bool) (ho : Ordered t s k)
    (hmin : ∀ m, minB t s k = some m → p ≤ m) :
    mapMove p n rear (ranges t s k) = addSpan n (ranges t s k) := by
  induction s generalizing k with
  | nil => simp [ranges, mapMove, addSpan]
  | node b e off lim sz d l r hl hr ihl ihr =>
    have ho0 := ho
    simp [Ordered] at ho
    obtain ⟨hbe, _, _, hminr, _, _, hol, hor⟩ := ho
    have hbmem : b + (k + off) ∈ begins _ (.node b e off lim sz d l r hl hr) k := by
      simp [begins, List.mem_append, List.mem_singleton]
    have hne : begins _ (.node b e off lim sz d l r hl hr) k ≠ [] := by
      intro hempty
      simp [hempty] at hbmem
    obtain ⟨mn, hmn⟩ := minB_some (.node b e off lim sz d l r hl hr) k hne
    have hp0 : p ≤ mn := hmin mn hmn
    have hp : p ≤ b + (k + off) := by
      have hge := (begin_facts (.node b e off lim sz d l r hl hr) k ho0).1
        (b + (k + off)) hbmem mn hmn
      omega
    have hend : p ≤ e + (k + off) := by
      have hx : e + (k + off) ∈ ends _ (.node b e off lim sz d l r hl hr) k := by
        simp [ends, List.mem_append, List.mem_singleton]
      have hge := ends_ge (.node b e off lim sz d l r hl hr) k ho0 (e + (k + off)) hx mn hmn
      omega
    have hleft : ∀ m, minB l hl (k + off) = some m → p ≤ m := by
      intro m hm
      exact hmin m (by simp [minB, hm])
    have hright : ∀ m, minB r hr (k + off) = some m → p ≤ m := by
      intro m hm
      have hge : b + (k + off) ≤ m := by simp [optGe, hm] at hminr; exact hminr
      omega
    have hl := ihl (k + off) hol hleft
    have hr := ihr (k + off) hor hright
    have hmove : moveEnd (b + (k + off)) (e + (k + off)) p n rear = e + (k + off) + n := by
      by_cases hlt : p < e + (k + off)
      · simp [moveEnd, hlt]
      · have heq : e + (k + off) = p := by omega
        have hs : b + (k + off) = p := by omega
        simp [moveEnd, hlt, heq, hs]
    simp [ranges, mapMove, addSpan, mapMove_append, addSpan_append, isSpan, spanOf, hl, hr,
      moveBegin, hp, hmove]

def adjPos (p n x : Int) : Int :=
  if x ≤ p then x else if p + n ≤ x then x - n else p

def deleteMove (p n : Int) : List Term → List Term
  | [] => []
  | x :: xs =>
    match isSpan x with
    | some (s, e, d) =>
      if s = e then
        .tuple #[.integer (adjPos p n s), .integer (adjPos p n e), d] :: deleteMove p n xs
      else if adjPos p n e ≤ adjPos p n s then deleteMove p n xs
      else .tuple #[.integer (adjPos p n s), .integer (adjPos p n e), d] :: deleteMove p n xs
    | none => x :: deleteMove p n xs

theorem deleteMove_append (p n : Int) (xs ys : List Term) :
    deleteMove p n (xs ++ ys) = deleteMove p n xs ++ deleteMove p n ys := by
  induction xs with
  | nil => simp [deleteMove]
  | cons x xs ih =>
    simp only [List.cons_append]
    cases hspan : isSpan x with
    | none => simp [deleteMove, hspan, ih]
    | some v =>
      cases v with
      | mk s rest =>
        cases rest with
        | mk e d =>
          by_cases heq : s = e
          · simp [deleteMove, hspan, heq, ih]
          · by_cases hdrop : adjPos p n e ≤ adjPos p n s
            · simp [deleteMove, hspan, heq, hdrop, ih]
            · simp [deleteMove, hspan, heq, hdrop, ih]

theorem deleteMove_still {t : Term} (s : Shape t) (k p n : Int) (ho : Ordered t s k)
    (hlim : limAt t s k < p) : deleteMove p n (ranges t s k) = ranges t s k := by
  induction s generalizing k with
  | nil => simp [ranges, deleteMove]
  | node b e off lim sz d l r hl hr ihl ihr =>
    simp [Ordered] at ho
    have hlimk : lim + (k + off) < p := by simp [limAt] at hlim; exact hlim
    have hleft : limAt l hl (k + off) < p := by
      have hbound := ho.2.2.2.2.1
      simp [limAt] at hbound
      simp [limAt]
      omega
    have hright : limAt r hr (k + off) < p := by
      have hbound := ho.2.2.2.2.2.1
      simp [limAt] at hbound
      simp [limAt]
      omega
    have hl := ihl (k + off) ho.2.2.2.2.2.2.1 hleft
    have hr := ihr (k + off) ho.2.2.2.2.2.2.2 hright
    have hbe := ho.1
    have hsle : b + (k + off) ≤ p := by
      have helim := ho.2.1
      omega
    have hele : e + (k + off) ≤ p := by
      have helim := ho.2.1
      omega
    have hadjs : adjPos p n (b + (k + off)) = b + (k + off) := by simp [adjPos, hsle]
    have hadje : adjPos p n (e + (k + off)) = e + (k + off) := by simp [adjPos, hele]
    by_cases heq : b + (k + off) = e + (k + off)
    · simp [ranges, deleteMove, deleteMove_append, isSpan, spanOf, hl, hr, hadjs, hadje, heq]
    · have hlt : b < e := by omega
      have hkeep : ¬ adjPos p n (e + (k + off)) ≤ adjPos p n (b + (k + off)) := by
        simp [hadjs, hadje]
        omega
      simp [ranges, deleteMove, deleteMove_append, isSpan, spanOf, hl, hr, hadjs, hadje, heq, hkeep,
        hlt]

theorem deleteMove_slide {t : Term} (s : Shape t) (k p n : Int) (hn : 0 ≤ n) (ho : Ordered t s k)
    (hmin : ∀ m, minB t s k = some m → p + n ≤ m) :
    deleteMove p n (ranges t s k) = addSpan (-n) (ranges t s k) := by
  induction s generalizing k with
  | nil => simp [ranges, deleteMove, addSpan]
  | node b e off lim sz d l r hl hr ihl ihr =>
    have ho0 := ho
    simp [Ordered] at ho
    obtain ⟨hbe, _, _, hminr, _, _, hol, hor⟩ := ho
    have hbmem : b + (k + off) ∈ begins _ (.node b e off lim sz d l r hl hr) k := by
      simp [begins, List.mem_append, List.mem_singleton]
    have hne : begins _ (.node b e off lim sz d l r hl hr) k ≠ [] := by
      intro hempty
      simp [hempty] at hbmem
    obtain ⟨mn, hmn⟩ := minB_some (.node b e off lim sz d l r hl hr) k hne
    have hp0 : p + n ≤ mn := hmin mn hmn
    have hp : p + n ≤ b + (k + off) := by
      have hge := (begin_facts (.node b e off lim sz d l r hl hr) k ho0).1
        (b + (k + off)) hbmem mn hmn
      omega
    have hend : p + n ≤ e + (k + off) := by
      have hx : e + (k + off) ∈ ends _ (.node b e off lim sz d l r hl hr) k := by
        simp [ends, List.mem_append, List.mem_singleton]
      have hge := ends_ge (.node b e off lim sz d l r hl hr) k ho0 (e + (k + off)) hx mn hmn
      omega
    have hleft : ∀ m, minB l hl (k + off) = some m → p + n ≤ m := by
      intro m hm
      exact hmin m (by simp [minB, hm])
    have hright : ∀ m, minB r hr (k + off) = some m → p + n ≤ m := by
      intro m hm
      have hge : b + (k + off) ≤ m := by simp [optGe, hm] at hminr; exact hminr
      omega
    have hl := ihl (k + off) hol hleft
    have hr := ihr (k + off) hor hright
    have hadjs : adjPos p n (b + (k + off)) = b + (k + off) - n := by
      by_cases hle : b + (k + off) ≤ p
      · have hn0 : n = 0 := by omega
        simp [adjPos, hle, hn0, Int.sub_zero]
      · simp [adjPos, hle, hp]
    have hadje : adjPos p n (e + (k + off)) = e + (k + off) - n := by
      by_cases hle : e + (k + off) ≤ p
      · have hn0 : n = 0 := by omega
        simp [adjPos, hle, hn0, Int.sub_zero]
      · simp [adjPos, hle, hend]
    by_cases heq : b + (k + off) = e + (k + off)
    · have hbeq : b = e := by omega
      simp [ranges, deleteMove, addSpan, deleteMove_append, addSpan_append, isSpan, spanOf, hl, hr,
        hadjs, hadje, heq, hbeq]
      have hbs : e + (k + off) - n = e + (k + off) + -n := by omega
      exact hbs
    · have hlt : b < e := by omega
      have hnot : ¬ e ≤ b := by omega
      have hkeep : ¬ adjPos p n (e + (k + off)) ≤ adjPos p n (b + (k + off)) := by
        simp [hadjs, hadje]
        omega
      simp [ranges, deleteMove, addSpan, deleteMove_append, addSpan_append, isSpan, spanOf, hl, hr,
        hadjs, hadje, heq, hkeep, hlt, hnot]
      have hbs : b + (k + off) - n = b + (k + off) + -n := by omega
      have hes : e + (k + off) - n = e + (k + off) + -n := by omega
      simp [hbs, hes]

theorem adj_code (x p n : Int) :
    (if p < x then max p (x - n) else x) = adjPos p n x := by
  by_cases hlt : p < x
  · by_cases hge : p + n ≤ x
    · have hnot : ¬ x ≤ p := by omega
      have hle : p ≤ x - n := by omega
      simp [hlt, adjPos, hnot, hge, Int.max_eq_right hle]
    · have hnot : ¬ x ≤ p := by omega
      have hle : x - n ≤ p := by omega
      simp [hlt, adjPos, hnot, hge, Int.max_eq_left hle]
  · have hle : x ≤ p := by omega
    simp [hlt, adjPos, hle]

theorem deleteMove_cat (p n : Int) (xs ys : List Term) (a : Term) :
    deleteMove p n ((xs ++ [a]) ++ ys) =
      (deleteMove p n xs ++ deleteMove p n [a]) ++ deleteMove p n ys := by
  rw [deleteMove_append, deleteMove_append]

theorem delete_keep (p n b0 e0 : Int) (d : Term) (xs ys : List Term) (hpoint : b0 = e0) :
    deleteMove p n xs ++
        .tuple #[.integer (adjPos p n b0), .integer (adjPos p n e0), d] :: deleteMove p n ys =
      deleteMove p n (xs ++ .tuple #[.integer b0, .integer e0, d] :: ys) := by
  have hcat := deleteMove_cat p n xs ys (.tuple #[.integer b0, .integer e0, d])
  simp [List.append_assoc, List.singleton_append] at hcat
  rw [hcat]
  simp [deleteMove, isSpan, spanOf, hpoint]

theorem delete_drop (p n b0 e0 : Int) (d : Term) (xs ys : List Term)
    (hneq : ¬ b0 = e0) (hclosed : adjPos p n e0 ≤ adjPos p n b0) :
    deleteMove p n xs ++ deleteMove p n ys =
      deleteMove p n (xs ++ .tuple #[.integer b0, .integer e0, d] :: ys) := by
  have hcat := deleteMove_cat p n xs ys (.tuple #[.integer b0, .integer e0, d])
  simp [List.append_assoc, List.singleton_append] at hcat
  rw [hcat]
  simp [deleteMove, isSpan, spanOf, hneq, hclosed]

theorem delete_open (p n b0 e0 : Int) (d : Term) (xs ys : List Term)
    (hneq : ¬ b0 = e0) (hopen : ¬ adjPos p n e0 ≤ adjPos p n b0) :
    deleteMove p n xs ++
        .tuple #[.integer (adjPos p n b0), .integer (adjPos p n e0), d] :: deleteMove p n ys =
      deleteMove p n (xs ++ .tuple #[.integer b0, .integer e0, d] :: ys) := by
  have hcat := deleteMove_cat p n xs ys (.tuple #[.integer b0, .integer e0, d])
  simp [List.append_assoc, List.singleton_append] at hcat
  rw [hcat]
  simp [deleteMove, isSpan, spanOf, hneq, hopen]

theorem ordered_base {t : Term} (s : Shape t) {k1 k2 : Int} (h : k1 = k2) :
    Ordered t s k1 ↔ Ordered t s k2 := by
  subst h
  exact Iff.rfl

theorem ordered_raise (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (base dk : Int) :
    Ordered (.tuple #[.integer b, .integer e, d, .integer (off + dk), .integer lim, .integer sz, l, r])
        (.node b e (off + dk) lim sz d l r hl hr) base ↔
      Ordered (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.node b e off lim sz d l r hl hr) (base + dk) := by
  simp [Ordered, minB, maxB, limAt]
  have hbase : base + (off + dk) = base + dk + off := by omega
  simp [hbase]

def touches (s e start stop : Int) : Bool :=
  decide (s < stop) && (decide (start < e) || (decide (s = e) && decide (start ≤ s)))

def kept (start stop : Int) : List Term → List Term
  | [] => []
  | x :: xs =>
    match isSpan x with
    | some (s, e, _) => if touches s e start stop then x :: kept start stop xs else kept start stop xs
    | none => x :: kept start stop xs

theorem kept_append (start stop : Int) (xs ys : List Term) :
    kept start stop (xs ++ ys) = kept start stop xs ++ kept start stop ys := by
  induction xs with
  | nil => simp [kept]
  | cons x xs ih =>
    simp only [List.cons_append]
    simp [kept, ih]
    cases isSpan x <;> simp
    split <;> simp [ih]

theorem kept_below {t : Term} (s : Shape t) (k start stop : Int) (ho : Ordered t s k)
    (hlim : limAt t s k < start) : kept start stop (ranges t s k) = [] := by
  induction s generalizing k with
  | nil => simp [ranges, kept]
  | node b e off lim sz d l r hl hr ihl ihr =>
    simp [Ordered] at ho
    have hlimk : lim + (k + off) < start := by simp [limAt] at hlim; exact hlim
    have hleft : limAt l hl (k + off) < start := by
      have hbound := ho.2.2.2.2.1
      simp [limAt] at hbound
      simp [limAt]
      omega
    have hright : limAt r hr (k + off) < start := by
      have hbound := ho.2.2.2.2.2.1
      simp [limAt] at hbound
      simp [limAt]
      omega
    have hl := ihl (k + off) ho.2.2.2.2.2.2.1 hleft
    have hr := ihr (k + off) ho.2.2.2.2.2.2.2 hright
    have hlt : ¬ start < e + (k + off) := by
      have helim := ho.2.1
      omega
    have hle : ¬ start ≤ b + (k + off) := by
      have hbe := ho.1
      have helim := ho.2.1
      omega
    simp [ranges, kept, kept_append, isSpan, spanOf, hl, hr, touches, decide_eq_false hlt,
      decide_eq_false hle]

theorem kept_ge {t : Term} (s : Shape t) (k start stop : Int) (ho : Ordered t s k)
    (hmin : ∀ m, minB t s k = some m → stop ≤ m) : kept start stop (ranges t s k) = [] := by
  induction s generalizing k with
  | nil => simp [ranges, kept]
  | node b e off lim sz d l r hl hr ihl ihr =>
    have ho0 := ho
    simp [Ordered] at ho
    obtain ⟨_, _, _, hminr, _, _, hol, hor⟩ := ho
    have hbmem : b + (k + off) ∈ begins _ (.node b e off lim sz d l r hl hr) k := by
      simp [begins, List.mem_append, List.mem_singleton]
    have hne : begins _ (.node b e off lim sz d l r hl hr) k ≠ [] := by
      intro hempty
      simp [hempty] at hbmem
    obtain ⟨mn, hmn⟩ := minB_some (.node b e off lim sz d l r hl hr) k hne
    have hp0 : stop ≤ mn := hmin mn hmn
    have hp : stop ≤ b + (k + off) := by
      have hge := (begin_facts (.node b e off lim sz d l r hl hr) k ho0).1
        (b + (k + off)) hbmem mn hmn
      omega
    have hleft : ∀ m, minB l hl (k + off) = some m → stop ≤ m := by
      intro m hm
      exact hmin m (by simp [minB, hm])
    have hright : ∀ m, minB r hr (k + off) = some m → stop ≤ m := by
      intro m hm
      have hge : b + (k + off) ≤ m := by simp [optGe, hm] at hminr; exact hminr
      omega
    have hl := ihl (k + off) hol hleft
    have hr := ihr (k + off) hor hright
    have hns : ¬ b + (k + off) < stop := by omega
    simp [ranges, kept, kept_append, isSpan, spanOf, hl, hr, touches, decide_eq_false hns]

theorem q_acc (t : Term) (s : Shape t) (k start stop : Int) (acc : List Term) (ho : Ordered t s k) :
    «q/5» t (.integer start) (.integer stop) (.integer k) (Term.list acc) =
      .ok (Term.list (List.reverse (kept start stop (ranges t s k)) ++ acc)) := by
  induction s generalizing k acc with
  | nil =>
    rw [«q/5».eq_def]
    simp [ranges, kept]
  | node b e off lim sz d l r hl hr ihl ihr =>
    have ho0 := ho
    simp [Ordered] at ho
    obtain ⟨hbe, _, _, hminr, _, _, hol, hor⟩ := ho
    rw [«q/5».eq_def]
    simp [«+/2_integers», «</2_integers»]
    by_cases hbelow : lim + (k + off) < start
    · simp [hbelow, kept_below (.node b e off lim sz d l r hl hr) k start stop ho0
        (by simp [limAt]; exact hbelow)]
    · simp [hbelow]
      have hleft := ihl (k + off) acc hol
      simp [hleft]
      by_cases hstop : stop ≤ b + (k + off)
      · simp [«>=/2_integers», hstop]
        have hrightMin : ∀ m, minB r hr (k + off) = some m → stop ≤ m := by
          intro m hm
          have hge : b + (k + off) ≤ m := by simp [optGe, hm] at hminr; exact hminr
          omega
        have hdropR := kept_ge hr (k + off) start stop hor hrightMin
        have hns : ¬ b + (k + off) < stop := by omega
        simp [ranges, kept, kept_append, isSpan, spanOf, hdropR, touches, decide_eq_false hns,
          List.append_nil]
      · simp [«>=/2_integers», hstop]
        have hbefore : b + (k + off) < stop := by omega
        by_cases hlt : start < e + (k + off)
        · have htouch : touches (b + (k + off)) (e + (k + off)) start stop = true := by
            simp [touches, decide_eq_true hbefore, decide_eq_true hlt]
          simp [hlt]
          have hcons : Term.cons
              (.tuple #[.integer (b + (k + off)), .integer (e + (k + off)), d])
              (Term.list (List.reverse (kept start stop (ranges l hl (k + off))) ++ acc)) =
              Term.list
                (.tuple #[.integer (b + (k + off)), .integer (e + (k + off)), d] ::
                  List.reverse (kept start stop (ranges l hl (k + off))) ++ acc) := by
            simp [Term.list_cons]
          simp [hcons]
          have hright := ihr (k + off)
            (.tuple #[.integer (b + (k + off)), .integer (e + (k + off)), d] ::
              List.reverse (kept start stop (ranges l hl (k + off))) ++ acc) hor
          rw [hright]
          simp [ranges, kept, kept_append, isSpan, spanOf, htouch, List.reverse_append,
            List.reverse_cons, List.append_assoc]
        · by_cases heqb : b = e
          · by_cases hge : start ≤ b + (k + off)
            · have hstopE : e + (k + off) < stop := by omega
              have hgeE : start ≤ e + (k + off) := by omega
              have htouch : touches (b + (k + off)) (e + (k + off)) start stop = true := by
                simp [touches, heqb, decide_eq_true hstopE, decide_eq_false hlt, decide_eq_true hgeE]
              simp [hlt, heqb, if_pos hgeE]
              have hcons : Term.cons
                  (.tuple #[.integer (e + (k + off)), .integer (e + (k + off)), d])
                  (Term.list (List.reverse (kept start stop (ranges l hl (k + off))) ++ acc)) =
                  Term.list
                    (.tuple #[.integer (e + (k + off)), .integer (e + (k + off)), d] ::
                      List.reverse (kept start stop (ranges l hl (k + off))) ++ acc) := by
                simp [Term.list_cons]
              rw [hcons]
              have hright := ihr (k + off)
                (.tuple #[.integer (e + (k + off)), .integer (e + (k + off)), d] ::
                  List.reverse (kept start stop (ranges l hl (k + off))) ++ acc) hor
              rw [hright]
              simp [heqb] at htouch
              simp [htouch, heqb, ranges, kept, kept_append, isSpan, spanOf, List.reverse_append,
                List.reverse_cons, List.append_assoc]
            · have hltE : ¬ start ≤ e + (k + off) := by omega
              have hfalse : touches (b + (k + off)) (e + (k + off)) start stop = false := by
                simp [touches, heqb, decide_eq_true hbefore, decide_eq_false hlt, decide_eq_false hltE]
              simp [hlt, heqb, if_neg hltE]
              have hright := ihr (k + off)
                (List.reverse (kept start stop (ranges l hl (k + off))) ++ acc) hor
              simp [hright, ranges, kept, kept_append, isSpan, spanOf, hfalse, List.reverse_append,
                List.append_assoc]
          · have hfalse : touches (b + (k + off)) (e + (k + off)) start stop = false := by
              simp [touches, heqb, decide_eq_true hbefore, decide_eq_false hlt]
            simp [hlt, if_neg heqb]
            have hright := ihr (k + off)
              (List.reverse (kept start stop (ranges l hl (k + off))) ++ acc) hor
            simp [hright, ranges, kept, kept_append, isSpan, spanOf, hfalse, List.reverse_append,
              List.append_assoc]

theorem query_eq (t : Term) (s : Shape t) (start stop : Int) (ho : Ordered t s 0) :
    «query/3» t (.integer start) (.integer stop) =
      .ok (Term.list (kept start stop (ranges t s 0))) := by
  rw [«query/3».eq_def]
  simp [q_acc t s 0 start stop [] ho, «rev/1»]
  have hrev := rev_list (List.reverse (kept start stop (ranges t s 0))) []
  simp [List.append_nil, List.reverse_reverse] at hrev
  exact hrev

theorem ranges_span {t : Term} (s : Shape t) (k : Int) :
    ∀ x ∈ ranges t s k, ∃ s0 e d, x = .tuple #[.integer s0, .integer e, d] := by
  induction s generalizing k with
  | nil => simp [ranges]
  | node b e off _ _ d l r hl hr ihl ihr =>
    intro x hx
    simp [ranges, List.mem_append, List.mem_singleton] at hx
    rcases hx with hx | hx | hx
    · exact ihl (k + off) x hx
    · exact ⟨b + (k + off), e + (k + off), d, hx⟩
    · exact ihr (k + off) x hx

theorem query_ranges_spec (xs : List Term) (start stop : Int)
    (hspan : ∀ x ∈ xs, ∃ s e d, x = .tuple #[.integer s, .integer e, d]) :
    «query_ranges/3» (Term.list xs) (.integer start) (.integer stop) =
      .ok (Term.list (kept start stop xs)) := by
  induction xs with
  | nil =>
    rw [«query_ranges/3».eq_def]
    simp [kept]
  | cons x xs ih =>
    rcases hspan x (by simp) with ⟨s, e, d, rfl⟩
    have htail : ∀ y ∈ xs, ∃ s e d, y = .tuple #[.integer s, .integer e, d] := by
      intro y hy
      exact hspan y (by simp [hy])
    have ih := ih htail
    rw [«query_ranges/3».eq_def]
    simp [Term.list_cons, «</2_integers», «>/2_integers», «==/2_integers», «>=/2_integers»,
      orElse_ite, andAlso_ite, ih, kept, isSpan, spanOf, touches]
    by_cases hlt : s < stop <;> by_cases hgt : start < e <;> by_cases heq : s = e <;>
      by_cases hge : start ≤ s <;>
      simp [hlt, hgt, heq, hge, Term.list_cons]
    repeat
      first
      | have hE : e < stop := by omega
        simp [hE, Term.list_cons]
      | have hE : ¬ e < stop := by omega
        simp [hE, Term.list_cons]
      | have hE : start ≤ e := by omega
        simp [hE, Term.list_cons]
      | have hE : ¬ start ≤ e := by omega
        simp [hE, Term.list_cons]

def Sized : {t : Term} → Shape t → Prop
  | _, .nil => True
  | _, .node _ _ _ _ sz _ l r hl hr =>
      0 ≤ sizeVal l hl ∧ 0 ≤ sizeVal r hr ∧
      sz = sizeVal l hl + sizeVal r hr + 1 ∧
      Sized hl ∧ Sized hr

theorem size_nonneg {t : Term} (s : Shape t) (hs : Sized s) : 0 ≤ sizeVal t s := by
  cases s with
  | nil => simp [sizeVal]
  | node _ _ _ _ _ _ _ _ _ _ =>
    unfold Sized at hs
    simp [sizeVal]
    omega

theorem sized_here {l r : Term} {sl : Shape l} {sr : Shape r}
    {b e off lim si : Int} {d : Term}
    (hsl : Sized sl) (hsr : Sized sr)
    (hsz : si = sizeVal l sl + sizeVal r sr + 1) :
    Sized (.node b e off lim si d l r sl sr) := by
  unfold Sized
  exact ⟨size_nonneg _ hsl, size_nonneg _ hsr, hsz, hsl, hsr⟩

theorem ordered_of_node (b e d off lim sz l r : Term) (k : Int) (v : Term)
    (h : check2 (.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩) (.integer k) = .ok v)
    (hne : v ≠ .atom "error")
    (ih : ∀ (t : Term) (k : Int) (v : Term),
      t.nesting < (Term.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩).nesting →
      check2 t (.integer k) = .ok v → v ≠ .atom "error" →
      ∃ s : Shape t, Ordered t s k ∧ v = summary t s k ∧ Sized s) :
    ∃ s : Shape (.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩),
      Ordered (.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩) s k ∧
        v = summary (.tuple ⟨[b, e, d, off, lim, sz, l, r]⟩) s k ∧
        Sized s := by
  unfold check2 at h
  rw [_root_.Elixir.Compos.ItreeLawsTest.«check/2».eq_def] at h
  cases b <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases e <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases off <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases lim <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  cases sz <;> try (simp [«is_integer/1», andAlso_false] at h; cases h; exact absurd rfl hne)
  simp [«is_integer/1», andAlso_true, «+/2_integers», pure_eq_ok] at h
  rename_i bi ei oi li si
  obtain ⟨lv, hlv, hrest⟩ := (bind_eq_ok _ _ _).1 h
  have lne : lv ≠ .atom "error" := by
    rintro rfl
    simp at hrest
    cases hrest
    exact absurd rfl hne
  obtain ⟨sl, hol, hsuml, hsl⟩ :=
    ih l (k + oi) lv (nesting_left bi ei oi li si d l r) (by unfold check2; exact hlv) lne
  cases sl with
  | nil =>
    simp [summary] at hsuml
    simp [hsuml] at hrest
    obtain ⟨rv, hrv, hrest2⟩ := (bind_eq_ok _ _ _).1 hrest
    have rne : rv ≠ .atom "error" := by
      rintro rfl
      simp at hrest2
      cases hrest2
      exact absurd rfl hne
    obtain ⟨sr, hor, hsumr, hsr⟩ :=
      ih r (k + oi) rv (nesting_right bi ei oi li si d (.atom "nil") r)
        (by unfold check2; exact hrv) rne
    cases sr with
    | nil =>
      simp [summary] at hsumr
      simp [hsumr, «==/2», «+/2_integers», «*/2_integers», «==/2_integers», «=</2_integers»,
        «>=/2_integers», max_int, andAlso_ite, andAlso_ite_left, orElse_ite, orElse_ite_left,
        andAlso_true, andAlso_false, pure_eq_ok] at hrest2
      by_cases hbe : bi ≤ ei
      · by_cases hsz : si = 1
        · by_cases hlim : li + (k + oi) = max (ei + (k + oi)) (-1)
          · simp [hbe, hsz, hlim] at hrest2
            cases hrest2
            have hle_end : ei ≤ li := by
              have hle : ei + (k + oi) ≤ max (ei + (k + oi)) (-1) := Int.le_max_left _ _
              have : ei + (k + oi) ≤ li + (k + oi) := by simpa [hlim] using hle
              omega
            have hlim_ge : -1 ≤ li + (k + oi) := by
              have hge : -1 ≤ max (ei + (k + oi)) (-1) := Int.le_max_right _ _
              simpa [hlim] using hge
            refine ⟨.node bi ei oi li si d (.atom "nil") (.atom "nil") .nil .nil, ?_, ?_,
              sized_here hsl hsr (by simp [sizeVal]; omega)⟩
            · simp [Ordered, minB, maxB, limAt, optLe, optGe, hol, hor, hbe, hle_end, hlim_ge]
            · simp [summary, minBOf, maxBOf, minTerm, maxTerm, hlim, hsz]
          · simp [hbe, hsz, hlim] at hrest2
            cases hrest2
            exact absurd rfl hne
        · simp [hbe, hsz] at hrest2
          cases hrest2
          exact absurd rfl hne
      · simp [hbe] at hrest2
        cases hrest2
        exact absurd rfl hne
    | node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2 =>
      obtain ⟨rmin, hrmin⟩ :=
        minBOf_node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2 (k + oi)
      obtain ⟨rmax, hrmax⟩ :=
        maxBOf_node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2 (k + oi)
      simp [summary, hrmin, hrmax, minTerm, maxTerm] at hsumr
      simp [hsumr, hrmin, hrmax, minTerm, maxTerm, «==/2», «+/2_integers», «*/2_integers»,
        «==/2_integers», «=</2_integers», «>=/2_integers», max_int, andAlso_ite, andAlso_ite_left,
        orElse_ite, orElse_ite_left, andAlso_true, andAlso_false, pure_eq_ok] at hrest2
      by_cases hbe : bi ≤ ei
      · by_cases hsz : si = sz2 + 1
        · by_cases hlim :
            li + (k + oi) = max (ei + (k + oi)) (max (-1) (lim2 + (k + oi + off2)))
          · by_cases hge : bi + (k + oi) ≤ rmin
            · have hle_end : ei ≤ li := by
                have hle : ei + (k + oi) ≤
                    max (ei + (k + oi)) (max (-1) (lim2 + (k + oi + off2))) :=
                  Int.le_max_left _ _
                have : ei + (k + oi) ≤ li + (k + oi) := by simpa [hlim] using hle
                omega
              have hrlim : lim2 + (k + oi + off2) ≤ li + (k + oi) := by
                have h1 : lim2 + (k + oi + off2) ≤ max (-1) (lim2 + (k + oi + off2)) :=
                  Int.le_max_right _ _
                have h2 : max (-1) (lim2 + (k + oi + off2)) ≤
                    max (ei + (k + oi)) (max (-1) (lim2 + (k + oi + off2))) :=
                  Int.le_max_right _ _
                have : lim2 + (k + oi + off2) ≤ li + (k + oi) := by
                  simpa [hlim] using Int.le_trans h1 h2
                omega
              have hneg : -1 ≤ li + (k + oi) := by
                have h1 : -1 ≤ max (-1) (lim2 + (k + oi + off2)) := Int.le_max_left _ _
                have h2 : max (-1) (lim2 + (k + oi + off2)) ≤
                    max (ei + (k + oi)) (max (-1) (lim2 + (k + oi + off2))) :=
                  Int.le_max_right _ _
                have : -1 ≤ li + (k + oi) := by simpa [hlim] using Int.le_trans h1 h2
                exact this
              by_cases hsmall : sz2 ≤ 1
              · simp [hbe, hsz, hlim, hge, hsmall] at hrest2
                cases hrest2
                refine ⟨.node bi ei oi li si d (.atom "nil")
                  (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                    .integer sz2, l2, r2])
                  .nil (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2), ?_, ?_,
                    sized_here hsl hsr (by simp [sizeVal]; omega)⟩
                · unfold Ordered
                  simp only [minB, maxB, limAt, optLe, optGe, minB_of, maxB_of, hol]
                  have hunfold : (match minBOf hl2 (k + oi + off2) with
                      | none => some (b2 + (k + oi + off2))
                      | some m => some m) = some rmin := by simpa [minBOf] using hrmin
                  simp [hunfold, hbe, hle_end, hge, hrlim, hneg, hor]
                · simp [summary, minTerm, hlim, hsz, minBOf]
                  have hparent : maxBOf (.node bi ei oi li si d (.atom "nil")
                      (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                        .integer sz2, l2, r2])
                      .nil (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2)) k = some rmax := by
                    have hinner : (match maxBOf hr2 (k + oi + off2) with
                        | none => some (b2 + (k + oi + off2))
                        | some m => some m) = some rmax := by simpa [maxBOf] using hrmax
                    simp [maxBOf, hinner]
                  simp [hparent, maxTerm]
              · by_cases hpos : 0 ≤ 3 * sz2
                · by_cases hnonpos : sz2 ≤ 0
                  · simp [hbe, hsz, hlim, hge, hsmall, hpos, hnonpos] at hrest2
                    cases hrest2
                    refine ⟨.node bi ei oi li si d (.atom "nil")
                  (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                    .integer sz2, l2, r2])
                  .nil (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2), ?_, ?_,
                    sized_here hsl hsr (by simp [sizeVal]; omega)⟩
                    · unfold Ordered
                      simp only [minB, maxB, limAt, optLe, optGe, minB_of, maxB_of, hol]
                      have hunfold : (match minBOf hl2 (k + oi + off2) with
                          | none => some (b2 + (k + oi + off2))
                          | some m => some m) = some rmin := by simpa [minBOf] using hrmin
                      simp [hunfold, hbe, hle_end, hge, hrlim, hneg, hor]
                    · simp [summary, minTerm, hlim, hsz, minBOf]
                      have hparent : maxBOf (.node bi ei oi li si d (.atom "nil")
                          (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                            .integer sz2, l2, r2])
                          .nil (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2)) k = some rmax := by
                        have hinner : (match maxBOf hr2 (k + oi + off2) with
                            | none => some (b2 + (k + oi + off2))
                            | some m => some m) = some rmax := by simpa [maxBOf] using hrmax
                        simp [maxBOf, hinner]
                      simp [hparent, maxTerm]
                  · simp [hbe, hsz, hlim, hge, hsmall, hpos, hnonpos] at hrest2
                    cases hrest2
                    exact absurd rfl hne
                · simp [hbe, hsz, hlim, hge, hsmall, hpos] at hrest2
                  cases hrest2
                  exact absurd rfl hne
            · simp [hbe, hsz, hlim, hge] at hrest2
              cases hrest2
              exact absurd rfl hne
          · simp [hbe, hsz, hlim] at hrest2
            cases hrest2
            exact absurd rfl hne
        · simp [hbe, hsz] at hrest2
          cases hrest2
          exact absurd rfl hne
      · simp [hbe] at hrest2
        cases hrest2
        exact absurd rfl hne
  | node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1 =>
    obtain ⟨lmin, hlmin⟩ := minBOf_node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1 (k + oi)
    obtain ⟨lmax, hlmax⟩ := maxBOf_node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1 (k + oi)
    simp [summary, hlmin, hlmax, minTerm, maxTerm] at hsuml
    simp [hsuml] at hrest
    obtain ⟨rv, hrv, hrest2⟩ := (bind_eq_ok _ _ _).1 hrest
    have rne : rv ≠ .atom "error" := by
      rintro rfl
      simp at hrest2
      cases hrest2
      exact absurd rfl hne
    obtain ⟨sr, hor, hsumr, hsr⟩ :=
      ih r (k + oi) rv (nesting_right bi ei oi li si d
        (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1, .integer sz1, l1, r1]) r)
        (by unfold check2; exact hrv) rne
    cases sr with
    | nil =>
      simp [summary] at hsumr
      simp [hsumr, hlmin, hlmax, minTerm, maxTerm, «==/2», «+/2_integers», «*/2_integers»,
        «==/2_integers», «=</2_integers», «>=/2_integers», max_int, andAlso_ite, andAlso_ite_left,
        orElse_ite, orElse_ite_left, andAlso_true, andAlso_false, pure_eq_ok] at hrest2
      by_cases hbe : bi ≤ ei
      · by_cases hsz : si = sz1 + 1
        · by_cases hlim : li + (k + oi) =
            max (ei + (k + oi)) (max (lim1 + (k + oi + off1)) (-1))
          · by_cases hmaxle : lmax ≤ bi + (k + oi)
            · have hle_end : ei ≤ li := by
                have hle : ei + (k + oi) ≤
                    max (ei + (k + oi)) (max (lim1 + (k + oi + off1)) (-1)) :=
                  Int.le_max_left _ _
                have : ei + (k + oi) ≤ li + (k + oi) := by simpa [hlim] using hle
                omega
              have hllim : lim1 + (k + oi + off1) ≤ li + (k + oi) := by
                have h1 : lim1 + (k + oi + off1) ≤ max (lim1 + (k + oi + off1)) (-1) :=
                  Int.le_max_left _ _
                have h2 : max (lim1 + (k + oi + off1)) (-1) ≤
                    max (ei + (k + oi)) (max (lim1 + (k + oi + off1)) (-1)) :=
                  Int.le_max_right _ _
                have : lim1 + (k + oi + off1) ≤ li + (k + oi) := by
                  simpa [hlim] using Int.le_trans h1 h2
                omega
              have hneg : -1 ≤ li + (k + oi) := by
                have h1 : -1 ≤ max (lim1 + (k + oi + off1)) (-1) := Int.le_max_right _ _
                have h2 : max (lim1 + (k + oi + off1)) (-1) ≤
                    max (ei + (k + oi)) (max (lim1 + (k + oi + off1)) (-1)) :=
                  Int.le_max_right _ _
                simpa [hlim] using Int.le_trans h1 h2
              by_cases hsmall : sz1 ≤ 1
              · simp [hbe, hsz, hlim, hmaxle, hsmall] at hrest2
                cases hrest2
                refine ⟨.node bi ei oi li si d
                  (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                    .integer sz1, l1, r1])
                  (.atom "nil") (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1) .nil, ?_, ?_,
                    sized_here hsl hsr (by simp [sizeVal]; omega)⟩
                · unfold Ordered
                  simp only [minB, maxB, limAt, optLe, optGe, minB_of, maxB_of, hor]
                  have hunfold : (match maxBOf hr1 (k + oi + off1) with
                      | none => some (b1 + (k + oi + off1))
                      | some m => some m) = some lmax := by simpa [maxBOf] using hlmax
                  simp [hunfold, hbe, hle_end, hmaxle, hllim, hneg, hol]
                · simp [summary, minTerm, maxTerm, minBOf, maxBOf, hlmin, hlim, hsz]
                  have hmininner : (match minBOf hl1 (k + oi + off1) with
                      | none => some (b1 + (k + oi + off1))
                      | some m => some m) = some lmin := by simpa [minBOf] using hlmin
                  simp [hmininner, minTerm]
              · by_cases hls : sz1 ≤ 0
                · by_cases hrs : 0 ≤ 3 * sz1
                  · simp [hbe, hsz, hlim, hmaxle, hsmall, hls, hrs] at hrest2
                    cases hrest2
                    refine ⟨.node bi ei oi li si d
                      (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                        .integer sz1, l1, r1])
                      (.atom "nil") (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1) .nil, ?_, ?_,
                        sized_here hsl hsr (by simp [sizeVal]; omega)⟩
                    · unfold Ordered
                      simp only [minB, maxB, limAt, optLe, optGe, minB_of, maxB_of, hor]
                      have hunfold : (match maxBOf hr1 (k + oi + off1) with
                          | none => some (b1 + (k + oi + off1))
                          | some m => some m) = some lmax := by simpa [maxBOf] using hlmax
                      simp [hunfold, hbe, hle_end, hmaxle, hllim, hneg, hol]
                    · simp [summary, minTerm, maxTerm, minBOf, maxBOf, hlmin, hlim, hsz]
                      have hmininner : (match minBOf hl1 (k + oi + off1) with
                          | none => some (b1 + (k + oi + off1))
                          | some m => some m) = some lmin := by simpa [minBOf] using hlmin
                      simp [hmininner, minTerm]
                  · simp [hbe, hsz, hlim, hmaxle, hsmall, hls, hrs] at hrest2
                    cases hrest2
                    exact absurd rfl hne
                · simp [hbe, hsz, hlim, hmaxle, hsmall, hls] at hrest2
                  cases hrest2
                  exact absurd rfl hne
            · simp [hbe, hsz, hlim, hmaxle] at hrest2
              cases hrest2
              exact absurd rfl hne
          · simp [hbe, hsz, hlim] at hrest2
            cases hrest2
            exact absurd rfl hne
        · simp [hbe, hsz] at hrest2
          cases hrest2
          exact absurd rfl hne
      · simp [hbe] at hrest2
        cases hrest2
        exact absurd rfl hne
    | node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2 =>
      obtain ⟨rmin, hrmin⟩ := minBOf_node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2 (k + oi)
      obtain ⟨rmax, hrmax⟩ := maxBOf_node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2 (k + oi)
      simp [summary, hrmin, hrmax, minTerm, maxTerm] at hsumr
      simp [hsumr, hlmin, hlmax, hrmin, hrmax, minTerm, maxTerm, «==/2», «+/2_integers»,
        «*/2_integers», «==/2_integers», «=</2_integers», «>=/2_integers», max_int,
        andAlso_ite, andAlso_ite_left, orElse_ite, orElse_ite_left, andAlso_true, andAlso_false,
        pure_eq_ok] at hrest2
      by_cases hbe : bi ≤ ei
      · by_cases hsz : si = sz1 + sz2 + 1
        · by_cases hlim : li + (k + oi) =
            max (ei + (k + oi)) (max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2)))
          · by_cases hmaxle : lmax ≤ bi + (k + oi)
            · by_cases hge : bi + (k + oi) ≤ rmin
              · have hle_end : ei ≤ li := by
                  have hle : ei + (k + oi) ≤ max (ei + (k + oi))
                      (max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2))) :=
                    Int.le_max_left _ _
                  have : ei + (k + oi) ≤ li + (k + oi) := by simpa [hlim] using hle
                  omega
                have hllim : lim1 + (k + oi + off1) ≤ li + (k + oi) := by
                  have h1 : lim1 + (k + oi + off1) ≤
                      max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2)) :=
                    Int.le_max_left _ _
                  have h2 : max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2)) ≤
                      max (ei + (k + oi))
                        (max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2))) :=
                    Int.le_max_right _ _
                  have : lim1 + (k + oi + off1) ≤ li + (k + oi) := by
                    simpa [hlim] using Int.le_trans h1 h2
                  omega
                have hrlim : lim2 + (k + oi + off2) ≤ li + (k + oi) := by
                  have h1 : lim2 + (k + oi + off2) ≤
                      max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2)) :=
                    Int.le_max_right _ _
                  have h2 : max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2)) ≤
                      max (ei + (k + oi))
                        (max (lim1 + (k + oi + off1)) (lim2 + (k + oi + off2))) :=
                    Int.le_max_right _ _
                  have : lim2 + (k + oi + off2) ≤ li + (k + oi) := by
                    simpa [hlim] using Int.le_trans h1 h2
                  omega
                by_cases hsmall : sz1 + sz2 ≤ 1
                · simp [hbe, hsz, hlim, hmaxle, hge, hsmall] at hrest2
                  cases hrest2
                  refine ⟨.node bi ei oi li si d
                    (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                      .integer sz1, l1, r1])
                    (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                      .integer sz2, l2, r2])
                    (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1)
                    (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2), ?_, ?_,
                      sized_here hsl hsr (by simp [sizeVal]; omega)⟩
                  · unfold Ordered
                    simp only [minB, maxB, limAt, optLe, optGe, minB_of, maxB_of]
                    have hleft : (match maxBOf hr1 (k + oi + off1) with
                        | none => some (b1 + (k + oi + off1))
                        | some m => some m) = some lmax := by simpa [maxBOf] using hlmax
                    have hrightm : (match minBOf hl2 (k + oi + off2) with
                        | none => some (b2 + (k + oi + off2))
                        | some m => some m) = some rmin := by simpa [minBOf] using hrmin
                    simp [hleft, hrightm, hbe, hle_end, hmaxle, hge, hllim, hrlim, hol, hor]
                  · simp [summary, minTerm, hlim, hsz, minBOf]
                    have hminp : minBOf (.node bi ei oi li si d
                        (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                          .integer sz1, l1, r1])
                        (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                          .integer sz2, l2, r2])
                        (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1)
                        (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2)) k = some lmin := by
                      have hinner : (match minBOf hl1 (k + oi + off1) with
                          | none => some (b1 + (k + oi + off1))
                          | some m => some m) = some lmin := by simpa [minBOf] using hlmin
                      simp [minBOf, hinner]
                    have hmaxp : maxBOf (.node bi ei oi li si d
                        (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                          .integer sz1, l1, r1])
                        (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                          .integer sz2, l2, r2])
                        (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1)
                        (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2)) k = some rmax := by
                      have hinner : (match maxBOf hr2 (k + oi + off2) with
                          | none => some (b2 + (k + oi + off2))
                          | some m => some m) = some rmax := by simpa [maxBOf] using hrmax
                      simp [maxBOf, hinner]
                    simp [hminp, hmaxp, maxTerm]
                    have hmininner : (match minBOf hl1 (k + oi + off1) with
                        | none => some (b1 + (k + oi + off1))
                        | some m => some m) = some lmin := by simpa [minBOf] using hlmin
                    simp [hmininner, minTerm]
                · by_cases hls : sz1 ≤ 3 * sz2
                  · by_cases hrs : sz2 ≤ 3 * sz1
                    · simp [hbe, hsz, hlim, hmaxle, hge, hsmall, hls, hrs] at hrest2
                      cases hrest2
                      refine ⟨.node bi ei oi li si d
                        (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                          .integer sz1, l1, r1])
                        (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                          .integer sz2, l2, r2])
                        (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1)
                        (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2), ?_, ?_,
                          sized_here hsl hsr (by simp [sizeVal]; omega)⟩
                      · unfold Ordered
                        simp only [minB, maxB, limAt, optLe, optGe, minB_of, maxB_of]
                        have hleft : (match maxBOf hr1 (k + oi + off1) with
                            | none => some (b1 + (k + oi + off1))
                            | some m => some m) = some lmax := by simpa [maxBOf] using hlmax
                        have hrightm : (match minBOf hl2 (k + oi + off2) with
                            | none => some (b2 + (k + oi + off2))
                            | some m => some m) = some rmin := by simpa [minBOf] using hrmin
                        simp [hleft, hrightm, hbe, hle_end, hmaxle, hge, hllim, hrlim, hol, hor]
                      · simp [summary, minTerm, hlim, hsz, minBOf]
                        have hminp : minBOf (.node bi ei oi li si d
                            (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                              .integer sz1, l1, r1])
                            (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                              .integer sz2, l2, r2])
                            (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1)
                            (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2)) k = some lmin := by
                          have hinner : (match minBOf hl1 (k + oi + off1) with
                              | none => some (b1 + (k + oi + off1))
                              | some m => some m) = some lmin := by simpa [minBOf] using hlmin
                          simp [minBOf, hinner]
                        have hmaxp : maxBOf (.node bi ei oi li si d
                            (.tuple #[.integer b1, .integer e1, d1, .integer off1, .integer lim1,
                              .integer sz1, l1, r1])
                            (.tuple #[.integer b2, .integer e2, d2, .integer off2, .integer lim2,
                              .integer sz2, l2, r2])
                            (.node b1 e1 off1 lim1 sz1 d1 l1 r1 hl1 hr1)
                            (.node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2)) k = some rmax := by
                          have hinner : (match maxBOf hr2 (k + oi + off2) with
                              | none => some (b2 + (k + oi + off2))
                              | some m => some m) = some rmax := by simpa [maxBOf] using hrmax
                          simp [maxBOf, hinner]
                        simp [hminp, hmaxp, maxTerm]
                        have hmininner : (match minBOf hl1 (k + oi + off1) with
                            | none => some (b1 + (k + oi + off1))
                            | some m => some m) = some lmin := by simpa [minBOf] using hlmin
                        simp [hmininner, minTerm]
                    · simp [hbe, hsz, hlim, hmaxle, hge, hsmall, hls, hrs] at hrest2
                      cases hrest2
                      exact absurd rfl hne
                  · simp [hbe, hsz, hlim, hmaxle, hge, hsmall, hls] at hrest2
                    cases hrest2
                    exact absurd rfl hne
              · simp [hbe, hsz, hlim, hmaxle, hge] at hrest2
                cases hrest2
                exact absurd rfl hne
            · simp [hbe, hsz, hlim, hmaxle] at hrest2
              cases hrest2
              exact absurd rfl hne
          · simp [hbe, hsz, hlim] at hrest2
            cases hrest2
            exact absurd rfl hne
        · simp [hbe, hsz] at hrest2
          cases hrest2
          exact absurd rfl hne
      · simp [hbe] at hrest2
        cases hrest2
        exact absurd rfl hne

theorem ordered_of_check (t : Term) (k : Int) (v : Term)
    (h : check2 t (.integer k) = .ok v) (hne : v ≠ .atom "error") :
    ∃ s : Shape t, Ordered t s k ∧ v = summary t s k ∧ Sized s := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t k v with
  | ind fuel ih =>
    cases t with
    | atom name =>
      unfold check2 at h
      rw [_root_.Elixir.Compos.ItreeLawsTest.«check/2».eq_def] at h
      by_cases hnil : name = "nil"
      · subst hnil
        simp [pure_eq_ok] at h
        cases h
        exact ⟨.nil, trivial, by simp [summary], by unfold Sized; trivial⟩
      · simp [hnil] at h
        cases h
        exact absurd rfl hne
    | tuple xs =>
      obtain ⟨ys⟩ := xs
      by_cases h8 : ys.length = 8
      · obtain ⟨b, e, d, off, lim, sz, l, r, rfl⟩ := of_length_eight ys h8
        refine ordered_of_node b e d off lim sz l r k v h hne ?_
        intro t k v hsmall hcheck hnev
        exact ih t.nesting (by omega) t k v (by unfold check2 at hcheck; exact hcheck) hnev rfl
      · have herr := check_bad ys k h8
        unfold check2 at herr
        unfold check2 at h
        rw [herr] at h
        cases h
        exact absurd rfl hne
    | _ =>
      unfold check2 at h
      rw [_root_.Elixir.Compos.ItreeLawsTest.«check/2».eq_def] at h
      simp at h
      cases h
      exact absurd rfl hne

theorem maxB_raise (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (base k : Int) :
    maxB (.tuple #[.integer b, .integer e, d, .integer (off + k), .integer lim, .integer sz, l, r])
        (.node b e (off + k) lim sz d l r hl hr) base =
      maxB (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.node b e off lim sz d l r hl hr) (base + k) := by
  simp [maxB]
  have hbase : base + (off + k) = base + k + off := by omega
  simp [hbase]

theorem minB_raise (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (base k : Int) :
    minB (.tuple #[.integer b, .integer e, d, .integer (off + k), .integer lim, .integer sz, l, r])
        (.node b e (off + k) lim sz d l r hl hr) base =
      minB (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.node b e off lim sz d l r hl hr) (base + k) := by
  simp [minB]
  have hbase : base + (off + k) = base + k + off := by omega
  simp [hbase]

theorem limAt_raise (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (base k : Int) :
    limAt (.tuple #[.integer b, .integer e, d, .integer (off + k), .integer lim, .integer sz, l, r])
        (.node b e (off + k) lim sz d l r hl hr) base =
      limAt (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.node b e off lim sz d l r hl hr) (base + k) := by
  simp [limAt]
  omega

theorem shift_ordered {t : Term} (s : Shape t) (k base : Int) (ho : Ordered t s (base + k)) :
    ∃ v, ∃ sv : Shape v, «shift/2» t (.integer k) = .ok v ∧ Ordered v sv base ∧
      ranges v sv base = ranges t s (base + k) ∧ v.nesting ≤ t.nesting := by
  cases s with
  | nil =>
    refine ⟨.atom "nil", .nil, shift_nil k, trivial, ?_, Nat.le_refl _⟩
    · simp [ranges]
  | node b e off lim sz d l r hl hr =>
    by_cases hk : k = 0
    · subst hk
      refine ⟨_, .node b e off lim sz d l r hl hr, shift_zero _, ?_, ?_, Nat.le_refl _⟩
      · simpa [Int.add_zero] using ho
      · simp [ranges]
    · refine ⟨_, .node b e (off + k) lim sz d l r hl hr,
        shift_node b e off lim sz d l r k hk,
        (ordered_raise b e off lim sz d l r hl hr base k).mpr ho, ?_, ?_⟩
      · simp [ranges]
        have hbase : base + (off + k) = base + k + off := by omega
        simp [hbase]
      · rw [nesting_fields, nesting_fields]
        exact Nat.le_refl _

theorem norm_ordered (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (base : Int)
    (ho : Ordered (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
      (.node b e off lim sz d l r hl hr) base) :
    ∃ l' r', ∃ (sl' : Shape l') (sr' : Shape r'),
      «norm/1» (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
        .ok (.tuple #[.integer (b + off), .integer (e + off), d, .integer 0, .integer (lim + off),
          .integer sz, l', r']) ∧
      Ordered l' sl' base ∧ Ordered r' sr' base ∧
      ranges l' sl' base = ranges l hl (base + off) ∧
      ranges r' sr' base = ranges r hr (base + off) ∧
      l'.nesting ≤ l.nesting ∧ r'.nesting ≤ r.nesting ∧
      ranges (.tuple #[.integer (b + off), .integer (e + off), d, .integer 0, .integer (lim + off),
          .integer sz, l', r'])
        (.node (b + off) (e + off) 0 (lim + off) sz d l' r' sl' sr') base =
        ranges (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
          (.node b e off lim sz d l r hl hr) base := by
  by_cases hoff : off = 0
  · subst hoff
    refine ⟨l, r, hl, hr, ?_, ?_, ?_, ?_, ?_, Nat.le_refl _, Nat.le_refl _, ?_⟩
    · simpa [Int.add_zero] using norm_zero b e lim sz d l r
    · simpa [Int.add_zero] using ho.2.2.2.2.2.2.1
    · simpa [Int.add_zero] using ho.2.2.2.2.2.2.2
    · simp [ranges]
    · simp [ranges]
    · simp [ranges, Int.add_zero]
  · obtain ⟨l', sl', hls, hol', hlr, hln⟩ := shift_ordered hl off base ho.2.2.2.2.2.2.1
    obtain ⟨r', sr', hrs, hor', hrr, hrn⟩ := shift_ordered hr off base ho.2.2.2.2.2.2.2
    refine ⟨l', r', sl', sr', ?_, hol', hor', hlr, hrr, hln, hrn, ?_⟩
    · rw [«norm/1».eq_def]
      simp [hoff, «+/2_integers», hls, hrs]
    · simp [ranges, hlr, hrr, Int.add_zero]
      have hb : b + off + base = b + (base + off) := by omega
      have he : e + off + base = e + (base + off) := by omega
      simp [hb, he]

theorem node_ranges (b2 e2 target : Int) (d lv rv : Term) (slv : Shape lv) (srv : Shape rv)
    (he : e2 = target) :
    ∃ v, ∃ sv : Shape v,
      «node/5» (.integer b2) (.integer e2) d lv rv = .ok v ∧
      ranges v sv 0 =
        ranges lv slv 0 ++ .tuple #[.integer b2, .integer target, d] :: ranges rv srv 0 := by
  let lim := max e2 (max (limVal lv slv) (limVal rv srv))
  let sz := sizeVal lv slv + sizeVal rv srv + 1
  refine ⟨.tuple #[.integer b2, .integer e2, d, .integer 0, .integer lim, .integer sz, lv, rv],
    .node b2 e2 0 lim sz d lv rv slv srv, node_spec b2 e2 d lv rv slv srv, ?_⟩
  simp [ranges, he, Int.add_zero]

theorem close_edit (b2 e2 : Int) (d lv rv : Term) (slv : Shape lv) (srv : Shape rv)
    (goalList : List Term)
    (hlist : goalList =
      ranges lv slv 0 ++ .tuple #[.integer b2, .integer e2, d] :: ranges rv srv 0) :
    ∃ v,
      «node/5» (.integer b2) (.integer e2) d lv rv = .ok v ∧
        ∃ sv : Shape v, ranges v sv 0 = goalList := by
  obtain ⟨v, sv, hv, hr⟩ := node_ranges b2 e2 e2 d lv rv slv srv rfl
  exact ⟨v, hv, sv, hlist ▸ hr⟩


theorem ig_ranges (t : Term) (s : Shape t) (p n : Int) (rear : Bool) (ho : Ordered t s 0) :
    ∃ v, ∃ sv : Shape v,
      «ig/4» t (.integer p) (.integer n) (if rear then .atom "true" else .atom "false") = .ok v ∧
      ranges v sv 0 = mapMove p n rear (ranges t s 0) := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t s p n rear with
  | ind fuel ih =>
    cases s with
    | nil =>
      refine ⟨.atom "nil", .nil, ?_, ?_⟩
      · simpa using ig_nil p n (if rear then .atom "true" else .atom "false")
      · simp [ranges, mapMove]
    | node b e off lim sz d l r hl hr =>
      by_cases hbelow : lim + off < p
      · refine ⟨_, .node b e off lim sz d l r hl hr, ?_, ?_⟩
        · simpa using ig_below b e off lim sz d l r p n
            (if rear then .atom "true" else .atom "false") hbelow
        · have hlim : limAt _ (.node b e off lim sz d l r hl hr) 0 < p := by
            simp [limAt]
            exact hbelow
          simpa using (mapMove_still (.node b e off lim sz d l r hl hr) 0 p n rear ho hlim).symm
      · obtain ⟨l', r', sl', sr', hnorm, hol', hor', hlr, hrr, hln, hrn, hwhole⟩ :=
          norm_ordered b e off lim sz d l r hl hr 0 ho
        have ho0 := ho
        simp [Ordered] at ho0
        obtain ⟨_, _, _, hminr, _, _, _hol, hor⟩ := ho0
        have lsmall : l'.nesting < fuel := by
          have hnest := nesting_left b e off lim sz d l r
          omega
        have rsmall : r'.nesting < fuel := by
          have hnest := nesting_right b e off lim sz d l r
          omega
        obtain ⟨lv, slv, hlv, hlrange⟩ := ih l'.nesting lsmall l' sl' p n rear hol' rfl
        have hsrc :
            ranges l' sl' 0 ++
              [.tuple #[.integer (b + off), .integer (e + off), d]] ++ ranges r' sr' 0 =
              ranges _ (.node b e off lim sz d l r hl hr) 0 := by
          simpa [ranges, Int.add_zero] using hwhole
        rw [«ig/4».eq_def]
        simp [«+/2_integers», «</2_integers», hbelow, hnorm, hlv]
        by_cases hb : p ≤ b + off
        · simp [hb]
          obtain ⟨rv, srv, hrv, hrangesR⟩ := shift_ranges sr' n 0
          simp [hrv]
          have hmin : ∀ m, minB r hr off = some m → p ≤ m := by
            intro m hm
            have hge : b + off ≤ m := by simp [optGe, hm] at hminr; exact hminr
            omega
          have hslide := mapMove_slide hr off p n rear hor hmin
          have hadd := ranges_base_add sr' 0 n
          have hR : ranges rv srv 0 = mapMove p n rear (ranges r' sr' 0) := by
            rw [hrangesR, hadd, hrr]
            simpa [Int.zero_add] using hslide.symm
          have hparts :
              mapMove p n rear (ranges _ (.node b e off lim sz d l r hl hr) 0) =
                ranges lv slv 0 ++
                  [.tuple #[.integer (b + off + n),
                    .integer (moveEnd (b + off) (e + off) p n rear), d]] ++
                  ranges rv srv 0 := by
            rw [← hsrc, mapMove_append, mapMove_append, ← hlrange, ← hR]
            simp [mapMove, isSpan, spanOf, moveBegin, hb]
          by_cases hlt : p < e + off
          · have hcond : p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p) := Or.inl hlt
            have hend : moveEnd (b + off) (e + off) p n rear = e + off + n := by
              simp [moveEnd, hcond]
            simp [hlt, Term.compareExact_atoms, hend] at hparts ⊢
            exact close_edit (b + off + n) (e + off + n) d lv rv slv srv _ hparts
          · by_cases heq : e + off = p
            · by_cases hrear : rear = true
              · have hcond : p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p) :=
                  Or.inr ⟨heq, Or.inl hrear⟩
                have hend : moveEnd (b + off) (e + off) p n rear = e + off + n := by
                  simp [moveEnd, hcond]
                simp [hend] at hparts
                simp only [if_neg hlt, if_pos heq, if_pos hrear, Term.compareExact_atoms]
                exact close_edit (b + off + n) (e + off + n) d lv rv slv srv _ hparts
              · by_cases hp : b + off = p
                · have hcond : p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p) :=
                    Or.inr ⟨heq, Or.inr hp⟩
                  have hend : moveEnd (b + off) (e + off) p n rear = e + off + n := by
                    simp [moveEnd, hcond]
                  simp [hend] at hparts
                  simp only [if_neg hlt, if_pos heq, if_neg hrear, if_pos hp,
                    Term.compareExact_atoms]
                  exact close_edit (b + off + n) (e + off + n) d lv rv slv srv _ hparts
                · have hnot : ¬ (p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p)) := by
                    intro hcond
                    rcases hcond with hlt' | ⟨_, hflag⟩
                    · exact hlt hlt'
                    · rcases hflag with hr | hs
                      · exact absurd hr hrear
                      · exact hp hs
                  have hend : moveEnd (b + off) (e + off) p n rear = e + off := by
                    simp [moveEnd, hnot]
                  simp [hend] at hparts
                  simp only [if_neg hlt, if_pos heq, if_neg hrear, if_neg hp,
                    Term.compareExact_atoms]
                  exact close_edit (b + off + n) (e + off) d lv rv slv srv _ hparts
            · have hnot : ¬ (p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p)) := by
                intro hcond
                rcases hcond with hlt' | ⟨heq', _⟩
                · exact hlt hlt'
                · exact heq heq'
              have hend : moveEnd (b + off) (e + off) p n rear = e + off := by
                simp [moveEnd, hnot]
              simp [hlt, heq, Term.compareExact_atoms, hend] at hparts ⊢
              exact close_edit (b + off + n) (e + off) d lv rv slv srv _ hparts
        · simp [hb]
          obtain ⟨rv, srv, hrv, hrangesR⟩ := ih r'.nesting rsmall r' sr' p n rear hor' rfl
          simp [hrv]
          have hparts :
              mapMove p n rear (ranges _ (.node b e off lim sz d l r hl hr) 0) =
                ranges lv slv 0 ++
                  [.tuple #[.integer (b + off),
                    .integer (moveEnd (b + off) (e + off) p n rear), d]] ++
                  ranges rv srv 0 := by
            rw [← hsrc, mapMove_append, mapMove_append, ← hlrange, ← hrangesR]
            simp [mapMove, isSpan, spanOf, moveBegin, hb]
          by_cases hlt : p < e + off
          · have hcond : p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p) := Or.inl hlt
            have hend : moveEnd (b + off) (e + off) p n rear = e + off + n := by
              simp [moveEnd, hcond]
            simp [hlt, Term.compareExact_atoms, hend] at hparts ⊢
            exact close_edit (b + off) (e + off + n) d lv rv slv srv _ hparts
          · by_cases heq : e + off = p
            · by_cases hrear : rear = true
              · have hcond : p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p) :=
                  Or.inr ⟨heq, Or.inl hrear⟩
                have hend : moveEnd (b + off) (e + off) p n rear = e + off + n := by
                  simp [moveEnd, hcond]
                simp [hend] at hparts
                simp only [if_neg hlt, if_pos heq, if_pos hrear, Term.compareExact_atoms]
                exact close_edit (b + off) (e + off + n) d lv rv slv srv _ hparts
              · by_cases hp : b + off = p
                · have hcond : p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p) :=
                    Or.inr ⟨heq, Or.inr hp⟩
                  have hend : moveEnd (b + off) (e + off) p n rear = e + off + n := by
                    simp [moveEnd, hcond]
                  simp [hend] at hparts
                  simp only [if_neg hlt, if_pos heq, if_neg hrear, if_pos hp,
                    Term.compareExact_atoms]
                  exact close_edit (b + off) (e + off + n) d lv rv slv srv _ hparts
                · have hnot : ¬ (p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p)) := by
                    intro hcond
                    rcases hcond with hlt' | ⟨_, hflag⟩
                    · exact hlt hlt'
                    · rcases hflag with hr | hs
                      · exact absurd hr hrear
                      · exact hp hs
                  have hend : moveEnd (b + off) (e + off) p n rear = e + off := by
                    simp [moveEnd, hnot]
                  simp [hend] at hparts
                  simp only [if_neg hlt, if_pos heq, if_neg hrear, if_neg hp,
                    Term.compareExact_atoms]
                  exact close_edit (b + off) (e + off) d lv rv slv srv _ hparts
            · have hnot : ¬ (p < e + off ∨ e + off = p ∧ (rear = true ∨ b + off = p)) := by
                intro hcond
                rcases hcond with hlt' | ⟨heq', _⟩
                · exact hlt hlt'
                · exact heq heq'
              have hend : moveEnd (b + off) (e + off) p n rear = e + off := by
                simp [moveEnd, hnot]
              simp [hlt, heq, Term.compareExact_atoms, hend] at hparts ⊢
              exact close_edit (b + off) (e + off) d lv rv slv srv _ hparts

theorem map_insert_spec (xs : List Term) (p n : Int) (rear : Bool)
    (hspan : ∀ x ∈ xs, ∃ s e d, x = .tuple #[.integer s, .integer e, d]) :
    «map_insert/4» (Term.list xs) (.integer p) (.integer n)
        (if rear then .atom "true" else .atom "false") =
      .ok (Term.list (mapMove p n rear xs)) := by
  induction xs with
  | nil =>
    rw [«map_insert/4».eq_def]
    simp [mapMove, pure_eq_ok]
  | cons x xs ih =>
    rcases hspan x (by simp) with ⟨s, e, d, rfl⟩
    have htail : ∀ y ∈ xs, ∃ s e d, y = .tuple #[.integer s, .integer e, d] := by
      intro y hy
      exact hspan y (by simp [hy])
    have ih := ih htail
    rw [Term.list_cons, «map_insert/4».eq_def]
    simp [«>=/2_integers», «>/2_integers», «==/2_integers», orElse_ite, andAlso_ite, ih, mapMove,
      isSpan, spanOf, pure_eq_ok, Term.list_cons]
    by_cases hbeg : p ≤ s <;> by_cases hlt : p < e <;> by_cases heq : e = p <;>
      by_cases hrear : rear = true <;> by_cases hp : s = p <;>
      simp [hbeg, hlt, heq, hrear, hp, Term.compareExact_atoms, moveBegin, moveEnd, Term.list_cons]

theorem shape_uniq {t : Term} (s1 s2 : Shape t) : s1 = s2 := by
  induction s1 with
  | nil =>
    cases s2
    rfl
  | node b e off lim sz d l r hl hr ihl ihr =>
    cases s2 with
    | node b2 e2 off2 lim2 sz2 d2 l2 r2 hl2 hr2 =>
      cases ihl hl2
      cases ihr hr2
      rfl

theorem nest_cons (xs ys zs : List Term) (a b : Term) :
    (xs ++ a :: ys) ++ b :: zs = xs ++ a :: (ys ++ b :: zs) := by
  simp [List.append_assoc]

theorem sized_shift {t : Term} (s : Shape t) (k : Int) (hs : Sized s) (v : Term) (sv : Shape v)
    (hv : «shift/2» t (.integer k) = .ok v) : Sized sv := by
  cases s with
  | nil =>
    rw [shift_nil] at hv
    cases hv
    cases sv with
    | nil =>
      unfold Sized
      trivial
  | node b e off lim sz d l r hl hr =>
    by_cases hk : k = 0
    · subst hk
      rw [shift_zero] at hv
      cases hv
      simpa [shape_uniq sv (.node b e off lim sz d l r hl hr)] using hs
    · rw [shift_node b e off lim sz d l r k hk] at hv
      cases hv
      cases sv with
      | node _ _ _ _ _ _ _ _ hl2 hr2 =>
        unfold Sized
        rw [shape_uniq hl2 hl, shape_uniq hr2 hr]
        unfold Sized at hs
        exact hs

theorem node_sized (b e : Int) (d lv rv : Term) (slv : Shape lv) (srv : Shape rv)
    (hsl : Sized slv) (hsr : Sized srv) :
    Sized (.node b e 0 (max e (max (limVal lv slv) (limVal rv srv)))
      (sizeVal lv slv + sizeVal rv srv + 1) d lv rv slv srv) := by
  unfold Sized
  refine ⟨size_nonneg slv hsl, size_nonneg srv hsr, ?_, hsl, hsr⟩
  simp [sizeVal]

theorem sized_of_node (b e : Int) (d lv rv : Term) (slv : Shape lv) (srv : Shape rv)
    (hsl : Sized slv) (hsr : Sized srv) (v : Term) (sv : Shape v)
    (hv : «node/5» (.integer b) (.integer e) d lv rv = .ok v) : Sized sv := by
  have h := hv
  simp [node_spec b e d lv rv slv srv] at h
  cases h
  simpa [shape_uniq sv (.node b e 0 (max e (max (limVal lv slv) (limVal rv srv)))
    (sizeVal lv slv + sizeVal rv srv + 1) d lv rv slv srv)] using
    node_sized b e d lv rv slv srv hsl hsr

theorem norm_sized (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (hs : Sized (.node b e off lim sz d l r hl hr)) :
    ∃ l' r', ∃ (_hl' : Shape l') (_hr' : Shape r'),
      «norm/1» (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
        .ok (.tuple #[.integer (b + off), .integer (e + off), d, .integer 0,
          .integer (lim + off), .integer sz, l', r']) ∧
      sizeVal l' _hl' = sizeVal l hl ∧ sizeVal r' _hr' = sizeVal r hr ∧
        Sized _hl' ∧ Sized _hr' ∧
        l'.nesting ≤ l.nesting ∧ r'.nesting ≤ r.nesting := by
  unfold Sized at hs
  by_cases hoff : off = 0
  · subst hoff
    refine ⟨l, r, hl, hr, ?_, rfl, rfl, hs.2.2.2.1, hs.2.2.2.2, Nat.le_refl _, Nat.le_refl _⟩
    simp [Int.add_zero, norm_zero]
  · obtain ⟨ls, hls, ⟨sls⟩⟩ := shift_shape hl off
    obtain ⟨rs, hrs, ⟨srs⟩⟩ := shift_shape hr off
    refine ⟨ls, rs, sls, srs, ?_,
      size_shift hl off ls sls hls, size_shift hr off rs srs hrs,
      sized_shift hl off hs.2.2.2.1 ls sls hls,
      sized_shift hr off hs.2.2.2.2 rs srs hrs,
      shift_nesting hl off ls hls, shift_nesting hr off rs hrs⟩
    rw [«norm/1».eq_def]
    simp [hoff, «+/2_integers», hls, hrs]

theorem rotate_l_ranges (b e : Int) (d l : Term) (hl : Shape l)
    (rb re rlim rsz : Int) (rd rl rr : Term) (hrl : Shape rl) (hrr : Shape rr)
    (hsl : Sized hl) (hsrl : Sized hrl) (hsrr : Sized hrr)
    (hsafe : sizeVal rl hrl < 2 * sizeVal rr hrr ∨ rl ≠ .atom "nil") :
    ∃ v, ∃ sv : Shape v,
      «rotate_l/5» (.integer b) (.integer e) d l
          (.tuple #[.integer rb, .integer re, rd, .integer 0, .integer rlim, .integer rsz, rl, rr]) =
        .ok v ∧
      ranges v sv 0 =
        ranges l hl 0 ++ .tuple #[.integer b, .integer e, d] ::
          (ranges rl hrl 0 ++ .tuple #[.integer rb, .integer re, rd] :: ranges rr hrr 0) ∧
      Sized sv := by
  rw [«rotate_l/5».eq_def]
  simp [size_spec hrl, size_spec hrr, «*/2_integers», «</2_integers»]
  by_cases hsmall : sizeVal rl hrl < 2 * sizeVal rr hrr
  · simp [hsmall]
    obtain ⟨inner, si, hi, hri⟩ := node_ranges b e e d l rl hl hrl rfl
    obtain ⟨v, sv, hv, hr⟩ := node_ranges rb re re rd inner rr si hrr rfl
    refine ⟨v, ?_, sv, ?_, ?_⟩
    · simp [hi, hv]
    · rw [hr, hri, nest_cons]
    · exact sized_of_node rb re rd inner rr si hrr
        (sized_of_node b e d l rl hl hrl hsl hsrl inner si hi) hsrr v sv hv
  · simp [hsmall]
    cases hrl with
    | nil =>
      exfalso
      rcases hsafe with hlt | hnot
      · exact hsmall hlt
      · exact hnot rfl
    | node mb me moff mlim msz md ml mr hml hmr =>
      obtain ⟨ml', mr', sml, smr, hnorm, _, _, hsml, hsmr, _, _⟩ :=
        norm_sized mb me moff mlim msz md ml mr hml hmr hsrl
      obtain ⟨normed, sn, hnorm2, hreq⟩ :=
        norm_ranges mb me moff mlim msz md ml mr hml hmr 0
      have heq : normed =
          .tuple #[.integer (mb + moff), .integer (me + moff), md, .integer 0,
            .integer (mlim + moff), .integer msz, ml', mr'] := by
        have h := hnorm2
        simp [hnorm] at h
        cases h
        rfl
      subst heq
      simp [hnorm]
      obtain ⟨leftN, sl, hleft, hleftR⟩ := node_ranges b e e d l ml' hl sml rfl
      obtain ⟨rightN, sr, hright, hrightR⟩ := node_ranges rb re re rd mr' rr smr hrr rfl
      obtain ⟨v, sv, hv, hr⟩ :=
        node_ranges (mb + moff) (me + moff) (me + moff) md leftN rightN sl sr rfl
      refine ⟨v, ?_, sv, ?_, ?_⟩
      · simp [hleft, hright, hv]
      · rw [hr, hleftR, hrightR, nest_cons]
        have hflat :
            ranges ml' sml 0 ++
                .tuple #[.integer (mb + moff), .integer (me + moff), md] :: ranges mr' smr 0 =
              ranges
                (.tuple #[.integer mb, .integer me, md, .integer moff, .integer mlim,
                  .integer msz, ml, mr])
                (.node mb me moff mlim msz md ml mr hml hmr) 0 := by
          cases sn with
          | node _ _ _ _ _ _ _ _ hl' hr' =>
            have hsL := shape_uniq sml hl'
            have hsR := shape_uniq smr hr'
            simpa [ranges, Int.add_zero, hsL, hsR] using hreq
        have hassoc :
            ranges ml' sml 0 ++
                .tuple #[.integer (mb + moff), .integer (me + moff), md] ::
                  (ranges mr' smr 0 ++
                    .tuple #[.integer rb, .integer re, rd] :: ranges rr hrr 0) =
              (ranges ml' sml 0 ++
                  .tuple #[.integer (mb + moff), .integer (me + moff), md] :: ranges mr' smr 0) ++
                .tuple #[.integer rb, .integer re, rd] :: ranges rr hrr 0 := by
          simp [List.append_assoc]
        rw [hassoc, hflat]
      · exact sized_of_node (mb + moff) (me + moff) md leftN rightN sl sr
          (sized_of_node b e d l ml' hl sml hsl hsml leftN sl hleft)
          (sized_of_node rb re rd mr' rr smr hrr hsmr hsrr rightN sr hright) v sv hv

theorem rotate_r_ranges (b e : Int) (d r : Term) (hr : Shape r)
    (lb le llim lsz : Int) (ld ll lr : Term) (hll : Shape ll) (hlr : Shape lr)
    (hsll : Sized hll) (hslr : Sized hlr) (hsr : Sized hr)
    (hsafe : sizeVal lr hlr < 2 * sizeVal ll hll ∨ lr ≠ .atom "nil") :
    ∃ v, ∃ sv : Shape v,
      «rotate_r/5» (.integer b) (.integer e) d
          (.tuple #[.integer lb, .integer le, ld, .integer 0, .integer llim, .integer lsz, ll, lr])
          r =
        .ok v ∧
      ranges v sv 0 =
        (ranges ll hll 0 ++ .tuple #[.integer lb, .integer le, ld] :: ranges lr hlr 0) ++
          .tuple #[.integer b, .integer e, d] :: ranges r hr 0 ∧
      Sized sv := by
  rw [«rotate_r/5».eq_def]
  simp [size_spec hlr, size_spec hll, «*/2_integers», «</2_integers»]
  by_cases hsmall : sizeVal lr hlr < 2 * sizeVal ll hll
  · simp [hsmall]
    obtain ⟨inner, si, hi, hri⟩ := node_ranges b e e d lr r hlr hr rfl
    obtain ⟨v, sv, hv, hrng⟩ := node_ranges lb le le ld ll inner hll si rfl
    refine ⟨v, ?_, sv, ?_, ?_⟩
    · simp [hi, hv]
    · rw [hrng, hri, ← nest_cons]
    · exact sized_of_node lb le ld ll inner hll si hsll
        (sized_of_node b e d lr r hlr hr hslr hsr inner si hi) v sv hv
  · simp [hsmall]
    cases hlr with
    | nil =>
      exfalso
      rcases hsafe with hlt | hnot
      · exact hsmall hlt
      · exact hnot rfl
    | node mb me moff mlim msz md ml mr hml hmr =>
      obtain ⟨ml', mr', sml, smr, hnorm, _, _, hsml, hsmr, _, _⟩ :=
        norm_sized mb me moff mlim msz md ml mr hml hmr hslr
      obtain ⟨normed, sn, hnorm2, hreq⟩ :=
        norm_ranges mb me moff mlim msz md ml mr hml hmr 0
      have heq : normed =
          .tuple #[.integer (mb + moff), .integer (me + moff), md, .integer 0,
            .integer (mlim + moff), .integer msz, ml', mr'] := by
        have h := hnorm2
        simp [hnorm] at h
        cases h
        rfl
      subst heq
      simp [hnorm]
      obtain ⟨leftN, sln, hleft, hleftR⟩ := node_ranges lb le le ld ll ml' hll sml rfl
      obtain ⟨rightN, srn, hright, hrightR⟩ := node_ranges b e e d mr' r smr hr rfl
      obtain ⟨v, sv, hv, hrng⟩ :=
        node_ranges (mb + moff) (me + moff) (me + moff) md leftN rightN sln srn rfl
      refine ⟨v, ?_, sv, ?_, ?_⟩
      · simp [hleft, hright, hv]
      · rw [hrng, hleftR, hrightR, nest_cons]
        have hflat :
            ranges ml' sml 0 ++
                .tuple #[.integer (mb + moff), .integer (me + moff), md] :: ranges mr' smr 0 =
              ranges
                (.tuple #[.integer mb, .integer me, md, .integer moff, .integer mlim,
                  .integer msz, ml, mr])
                (.node mb me moff mlim msz md ml mr hml hmr) 0 := by
          cases sn with
          | node _ _ _ _ _ _ _ _ hl' hr' =>
            have hsL := shape_uniq sml hl'
            have hsR := shape_uniq smr hr'
            simpa [ranges, Int.add_zero, hsL, hsR] using hreq
        have hinner :
            ranges ml' sml 0 ++
                .tuple #[.integer (mb + moff), .integer (me + moff), md] ::
                  (ranges mr' smr 0 ++ .tuple #[.integer b, .integer e, d] :: ranges r hr 0) =
              (ranges ml' sml 0 ++
                  .tuple #[.integer (mb + moff), .integer (me + moff), md] :: ranges mr' smr 0) ++
                .tuple #[.integer b, .integer e, d] :: ranges r hr 0 := by
          simp [List.append_assoc]
        rw [hinner]
        have houter :=
          (nest_cons (ranges ll hll 0)
            (ranges ml' sml 0 ++
              .tuple #[.integer (mb + moff), .integer (me + moff), md] :: ranges mr' smr 0)
            (ranges r hr 0)
            (.tuple #[.integer lb, .integer le, ld])
            (.tuple #[.integer b, .integer e, d])).symm
        rw [houter, hflat, nest_cons]
      · exact sized_of_node (mb + moff) (me + moff) md leftN rightN sln srn
          (sized_of_node lb le ld ll ml' hll sml hsll hsml leftN sln hleft)
          (sized_of_node b e d mr' r smr hr hsmr hsr rightN srn hright) v sv hv

theorem balance_ranges (b e : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (hsl : Sized hl) (hsr : Sized hr) :
    ∃ v, ∃ sv : Shape v,
      «balance/5» (.integer b) (.integer e) d l r = .ok v ∧
      ranges v sv 0 =
        ranges l hl 0 ++ .tuple #[.integer b, .integer e, d] :: ranges r hr 0 ∧
      Sized sv := by
  rw [«balance/5».eq_def]
  simp [size_spec hl, size_spec hr, «+/2_integers», «=</2_integers»]
  by_cases hsum : sizeVal l hl + sizeVal r hr ≤ 1
  · simp [hsum]
    obtain ⟨v, sv, hv, hrng⟩ := node_ranges b e e d l r hl hr rfl
    refine ⟨v, ?_, sv, ?_, ?_⟩
    · simp [hv]
    · exact hrng
    · exact sized_of_node b e d l r hl hr hsl hsr v sv hv
  · simp [hsum, «*/2_integers», «>/2_integers»]
    by_cases hbigR : sizeVal r hr > 3 * sizeVal l hl
    · simp [hbigR]
      cases hr with
      | nil =>
        exfalso
        have hnn := size_nonneg hl hsl
        have hzero : sizeVal (.atom "nil") .nil = 0 := rfl
        rw [hzero] at hbigR
        omega
      | node rb re roff rlim rsz rd rl rr hrl hrr =>
        have hsNode := hsr
        unfold Sized at hsr
        have hself : sizeVal
            (.tuple #[.integer rb, .integer re, rd, .integer roff, .integer rlim, .integer rsz, rl, rr])
            (.node rb re roff rlim rsz rd rl rr hrl hrr) = rsz := rfl
        rw [hself] at hbigR hsum
        obtain ⟨rl', rr', srl, srr, hnorm, hszL, hszR, hsrl, hsrr, _, _⟩ :=
          norm_sized rb re roff rlim rsz rd rl rr hrl hrr hsNode
        obtain ⟨normed, sn, hnorm2, hreq⟩ :=
          norm_ranges rb re roff rlim rsz rd rl rr hrl hrr 0
        have heq : normed =
            .tuple #[.integer (rb + roff), .integer (re + roff), rd, .integer 0,
              .integer (rlim + roff), .integer rsz, rl', rr'] := by
          have h := hnorm2
          simp [hnorm] at h
          cases h
          rfl
        subst heq
        have hsafe : sizeVal rl' srl < 2 * sizeVal rr' srr ∨ rl' ≠ .atom "nil" := by
          by_cases hnil : rl' = .atom "nil"
          · left
            have hz : sizeVal rl' srl = 0 := by
              cases srl with
              | nil => rfl
              | node _ _ _ _ _ _ _ _ _ _ => cases hnil
            have hpos : 0 < sizeVal rr' srr := by
              rw [hszR]
              by_cases hgt : 0 < sizeVal rr hrr
              · exact hgt
              · exfalso
                have hrrZ : sizeVal rr hrr = 0 := by
                  have hnn := hsr.2.1
                  omega
                have hrlZ : sizeVal rl hrl = 0 := by
                  rw [← hszL]
                  exact hz
                have hrsz1 : rsz = 1 := by
                  have heqSz := hsr.2.2.1
                  omega
                omega
            have : sizeVal rl' srl < 2 * sizeVal rr' srr := by
              omega
            exact this
          · exact Or.inr hnil
        obtain ⟨v, sv, hv, hrng, hsv⟩ :=
          rotate_l_ranges b e d l hl (rb + roff) (re + roff) (rlim + roff) rsz rd rl' rr'
            srl srr hsl hsrl hsrr hsafe
        refine ⟨v, ?_, sv, ?_, ?_⟩
        · simp [hnorm, hv]
        · rw [hrng]
          have hflat :
              ranges rl' srl 0 ++
                  .tuple #[.integer (rb + roff), .integer (re + roff), rd] :: ranges rr' srr 0 =
                ranges
                  (.tuple #[.integer rb, .integer re, rd, .integer roff, .integer rlim,
                    .integer rsz, rl, rr])
                  (.node rb re roff rlim rsz rd rl rr hrl hrr) 0 := by
            cases sn with
            | node _ _ _ _ _ _ _ _ hl' hr' =>
              have hsL := shape_uniq srl hl'
              have hsR := shape_uniq srr hr'
              simpa [ranges, Int.add_zero, hsL, hsR] using hreq
          rw [hflat]
        · exact hsv
    · simp [hbigR, «*/2_integers», «>/2_integers»]
      by_cases hbigL : sizeVal l hl > 3 * sizeVal r hr
      · simp [hbigL]
        cases hl with
        | nil =>
          exfalso
          have hnn := size_nonneg hr hsr
          have hzero : sizeVal (.atom "nil") .nil = 0 := rfl
          rw [hzero] at hbigL
          omega
        | node lb le loff llim lsz ld ll lr hll hlr =>
          have hsNode := hsl
          unfold Sized at hsl
          have hself : sizeVal
              (.tuple #[.integer lb, .integer le, ld, .integer loff, .integer llim, .integer lsz, ll, lr])
              (.node lb le loff llim lsz ld ll lr hll hlr) = lsz := rfl
          rw [hself] at hbigL hsum
          obtain ⟨ll', lr', sll, slr, hnorm, hszL, hszR, hsll, hslr, _, _⟩ :=
            norm_sized lb le loff llim lsz ld ll lr hll hlr hsNode
          obtain ⟨normed, sn, hnorm2, hreq⟩ :=
            norm_ranges lb le loff llim lsz ld ll lr hll hlr 0
          have heq : normed =
              .tuple #[.integer (lb + loff), .integer (le + loff), ld, .integer 0,
                .integer (llim + loff), .integer lsz, ll', lr'] := by
            have h := hnorm2
            simp [hnorm] at h
            cases h
            rfl
          subst heq
          have hsafe : sizeVal lr' slr < 2 * sizeVal ll' sll ∨ lr' ≠ .atom "nil" := by
            by_cases hnil : lr' = .atom "nil"
            · left
              have hz : sizeVal lr' slr = 0 := by
                cases slr with
                | nil => rfl
                | node _ _ _ _ _ _ _ _ _ _ => cases hnil
              have hpos : 0 < sizeVal ll' sll := by
                rw [hszL]
                by_cases hgt : 0 < sizeVal ll hll
                · exact hgt
                · exfalso
                  have hllZ : sizeVal ll hll = 0 := by
                    have hnn := hsl.1
                    omega
                  have hlrZ : sizeVal lr hlr = 0 := by
                    rw [← hszR]
                    exact hz
                  have hlsz1 : lsz = 1 := by
                    have heqSz := hsl.2.2.1
                    omega
                  omega
              have : sizeVal lr' slr < 2 * sizeVal ll' sll := by
                omega
              exact this
            · exact Or.inr hnil
          obtain ⟨v, sv, hv, hrng, hsv⟩ :=
            rotate_r_ranges b e d r hr (lb + loff) (le + loff) (llim + loff) lsz ld ll' lr'
              sll slr hsll hslr hsr hsafe
          refine ⟨v, ?_, sv, ?_, ?_⟩
          · simp [hnorm, hv]
          · rw [hrng]
            have hflat :
                ranges ll' sll 0 ++
                    .tuple #[.integer (lb + loff), .integer (le + loff), ld] :: ranges lr' slr 0 =
                  ranges
                    (.tuple #[.integer lb, .integer le, ld, .integer loff, .integer llim,
                      .integer lsz, ll, lr])
                    (.node lb le loff llim lsz ld ll lr hll hlr) 0 := by
              cases sn with
              | node _ _ _ _ _ _ _ _ hl' hr' =>
                have hsL := shape_uniq sll hl'
                have hsR := shape_uniq slr hr'
                simpa [ranges, Int.add_zero, hsL, hsR] using hreq
            rw [hflat]
          · exact hsv
      · simp [hbigL]
        obtain ⟨v, sv, hv, hrng⟩ := node_ranges b e e d l r hl hr rfl
        refine ⟨v, ?_, sv, ?_, ?_⟩
        · simp [hv]
        · exact hrng
        · exact sized_of_node b e d l r hl hr hsl hsr v sv hv

theorem norm_flat (b e off lim sz : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (l' r' : Term) (hl' : Shape l') (hr' : Shape r')
    (hn : «norm/1» (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
      .ok (.tuple #[.integer (b + off), .integer (e + off), d, .integer 0,
        .integer (lim + off), .integer sz, l', r'])) :
    ranges l' hl' 0 ++
        .tuple #[.integer (b + off), .integer (e + off), d] :: ranges r' hr' 0 =
      ranges (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.node b e off lim sz d l r hl hr) 0 := by
  obtain ⟨normed, sn, hnorm2, hreq⟩ := norm_ranges b e off lim sz d l r hl hr 0
  have heq : normed =
      .tuple #[.integer (b + off), .integer (e + off), d, .integer 0,
        .integer (lim + off), .integer sz, l', r'] := by
    have h := hnorm2
    simp [hn] at h
    cases h
    rfl
  subst heq
  cases sn with
  | node _ _ _ _ _ _ _ _ hL hR =>
    have hsL := shape_uniq hl' hL
    have hsR := shape_uniq hr' hR
    simpa [ranges, Int.add_zero, hsL, hsR] using hreq

theorem insert_min_ranges (b e : Int) (d t : Term) (s : Shape t) (hs : Sized s) :
    ∃ v, ∃ sv : Shape v,
      «insert_min/4» (.integer b) (.integer e) d t = .ok v ∧
      ranges v sv 0 = .tuple #[.integer b, .integer e, d] :: ranges t s 0 ∧
      Sized sv := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t s b e d with
  | ind fuel ih =>
    cases s with
    | nil =>
      rw [«insert_min/4».eq_def]
      obtain ⟨v, sv, hv, hrng⟩ :=
        node_ranges b e e d (.atom "nil") (.atom "nil") .nil .nil rfl
      refine ⟨v, sv, ?_, ?_, ?_⟩
      · simp [hv]
      · simpa [ranges] using hrng
      · exact sized_of_node b e d (.atom "nil") (.atom "nil") .nil .nil
          (by unfold Sized; trivial) (by unfold Sized; trivial) v sv hv
    | node tb te toff tlim tsz td tl tr htl htr =>
      obtain ⟨tl', tr', stl, str, hnorm, _, _, htlS, htrS, hln, _⟩ :=
        norm_sized tb te toff tlim tsz td tl tr htl htr hs
      have lsmall : tl'.nesting < fuel := by
        have hleft := nesting_left tb te toff tlim tsz td tl tr
        omega
      obtain ⟨lv, slv, hlv, hlrange, hsv⟩ :=
        ih tl'.nesting lsmall b e d tl' stl htlS rfl
      obtain ⟨v, sv, hv, hrng, hvs⟩ :=
        balance_ranges (tb + toff) (te + toff) td lv tr' slv str hsv htrS
      refine ⟨v, sv, ?_, ?_, ?_⟩
      · rw [«insert_min/4».eq_def]
        simp [hnorm, hlv, hv]
      · rw [hrng, hlrange, List.cons_append]
        have hflat :=
          norm_flat tb te toff tlim tsz td tl tr htl htr tl' tr' stl str hnorm
        simp [hflat]
      · exact hvs

theorem insert_max_ranges (b e : Int) (d t : Term) (s : Shape t) (hs : Sized s) :
    ∃ v, ∃ sv : Shape v,
      «insert_max/4» (.integer b) (.integer e) d t = .ok v ∧
      ranges v sv 0 = ranges t s 0 ++ .tuple #[.integer b, .integer e, d] :: [] ∧
      Sized sv := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t s b e d with
  | ind fuel ih =>
    cases s with
    | nil =>
      rw [«insert_max/4».eq_def]
      obtain ⟨v, sv, hv, hrng⟩ :=
        node_ranges b e e d (.atom "nil") (.atom "nil") .nil .nil rfl
      refine ⟨v, sv, ?_, ?_, ?_⟩
      · simp [hv]
      · simpa [ranges] using hrng
      · exact sized_of_node b e d (.atom "nil") (.atom "nil") .nil .nil
          (by unfold Sized; trivial) (by unfold Sized; trivial) v sv hv
    | node tb te toff tlim tsz td tl tr htl htr =>
      obtain ⟨tl', tr', stl, str, hnorm, _, _, htlS, htrS, _, hrn⟩ :=
        norm_sized tb te toff tlim tsz td tl tr htl htr hs
      have rsmall : tr'.nesting < fuel := by
        have hright := nesting_right tb te toff tlim tsz td tl tr
        omega
      obtain ⟨rv, srv, hrv, hrrange, hsv⟩ :=
        ih tr'.nesting rsmall b e d tr' str htrS rfl
      obtain ⟨v, sv, hv, hrng, hvs⟩ :=
        balance_ranges (tb + toff) (te + toff) td tl' rv stl srv htlS hsv
      refine ⟨v, sv, ?_, ?_, ?_⟩
      · rw [«insert_max/4».eq_def]
        simp [hnorm, hrv, hv]
      · rw [hrng, hrrange]
        have hjoin :=
          nest_cons (ranges tl' stl 0) (ranges tr' str 0) []
            (.tuple #[.integer (tb + toff), .integer (te + toff), td])
            (.tuple #[.integer b, .integer e, d])
        rw [← hjoin]
        have hflat :=
          norm_flat tb te toff tlim tsz td tl tr htl htr tl' tr' stl str hnorm
        simp [hflat]
      · exact hvs

theorem link_ranges (b e : Int) (d l r : Term) (hl : Shape l) (hr : Shape r)
    (hsl : Sized hl) (hsr : Sized hr) :
    ∃ v, ∃ sv : Shape v,
      «link/5» (.integer b) (.integer e) d l r = .ok v ∧
      ranges v sv 0 =
        ranges l hl 0 ++ .tuple #[.integer b, .integer e, d] :: ranges r hr 0 ∧
      Sized sv := by
  induction hfuel : l.nesting + r.nesting using Nat.strongRecOn generalizing l r hl hr with
  | ind fuel ih =>
    cases hl with
    | nil =>
      rw [«link/5».eq_def]
      obtain ⟨v, sv, hv, hrng, hsv⟩ := insert_min_ranges b e d r hr hsr
      refine ⟨v, sv, ?_, ?_, ?_⟩
      · simp [hv]
      · simpa [ranges] using hrng
      · exact hsv
    | node lb le loff llim lsz ld ll lr hll hlr =>
      let lT : Term :=
        .tuple #[.integer lb, .integer le, ld, .integer loff, .integer llim, .integer lsz, ll, lr]
      cases hr with
      | nil =>
        rw [«link/5».eq_def]
        obtain ⟨v, sv, hv, hrng, hsv⟩ :=
          insert_max_ranges b e d lT (.node lb le loff llim lsz ld ll lr hll hlr) hsl
        refine ⟨v, sv, ?_, ?_, ?_⟩
        · simp [lT, hv]
        · simpa [lT, ranges, Int.add_zero, List.singleton_append, List.append_assoc] using hrng
        · exact hsv
      | node rb re roff rlim rsz rd rl rr hrl hrr =>
        let rT : Term :=
          .tuple #[.integer rb, .integer re, rd, .integer roff, .integer rlim, .integer rsz, rl, rr]
        rw [«link/5».eq_def]
        simp [size_spec (.node lb le loff llim lsz ld ll lr hll hlr),
          size_spec (.node rb re roff rlim rsz rd rl rr hrl hrr), sizeVal, «*/2_integers», «</2_integers»]
        by_cases hbigR : 3 * lsz < rsz
        · simp [hbigR]
          obtain ⟨rl', rr', srl, srr, hnorm, _, _, hsrl, hsrr, hln, _⟩ :=
            norm_sized rb re roff rlim rsz rd rl rr hrl hrr hsr
          have hsmall : lT.nesting + rl'.nesting < fuel := by
            have hleft := nesting_left rb re roff rlim rsz rd rl rr
            have hsum : lT.nesting + rT.nesting = fuel := hfuel
            unfold lT at ⊢
            unfold lT rT at hsum
            omega
          obtain ⟨linked, slink, hlink, hlinkR, hslink⟩ :=
            ih (lT.nesting + rl'.nesting) hsmall lT rl'
              (.node lb le loff llim lsz ld ll lr hll hlr) srl hsl hsrl rfl
          obtain ⟨v, sv, hv, hrng, hvs⟩ :=
            balance_ranges (rb + roff) (re + roff) rd linked rr' slink srr hslink hsrr
          refine ⟨v, ?_, sv, ?_, ?_⟩
          · simp [lT, hnorm, hlink, hv]
          · rw [hrng, hlinkR, nest_cons]
            have hflat :=
              norm_flat rb re roff rlim rsz rd rl rr hrl hrr rl' rr' srl srr hnorm
            simp [lT, hflat]
          · exact hvs
        · simp [hbigR, «*/2_integers», «</2_integers»]
          by_cases hbigL : 3 * rsz < lsz
          · simp [hbigL]
            obtain ⟨ll', lr', sll, slr, hnorm, _, _, hsll, hslr, _, hrn⟩ :=
              norm_sized lb le loff llim lsz ld ll lr hll hlr hsl
            have hsmall : lr'.nesting + rT.nesting < fuel := by
              have hright := nesting_right lb le loff llim lsz ld ll lr
              have hsum : lT.nesting + rT.nesting = fuel := hfuel
              unfold rT at ⊢
              unfold lT rT at hsum
              omega
            obtain ⟨linked, slink, hlink, hlinkR, hslink⟩ :=
              ih (lr'.nesting + rT.nesting) hsmall lr' rT slr
                (.node rb re roff rlim rsz rd rl rr hrl hrr) hslr hsr rfl
            obtain ⟨v, sv, hv, hrng, hvs⟩ :=
              balance_ranges (lb + loff) (le + loff) ld ll' linked sll slink hsll hslink
            refine ⟨v, ?_, sv, ?_, ?_⟩
            · simp [rT, hnorm, hlink, hv]
            · rw [hrng, hlinkR]
              have hflat :=
                norm_flat lb le loff llim lsz ld ll lr hll hlr ll' lr' sll slr hnorm
              have hjoin :=
                nest_cons (ranges ll' sll 0) (ranges lr' slr 0)
                  (ranges rT (.node rb re roff rlim rsz rd rl rr hrl hrr) 0)
                  (.tuple #[.integer (lb + loff), .integer (le + loff), ld])
                  (.tuple #[.integer b, .integer e, d])
              rw [← hjoin, hflat]
            · exact hvs
          · simp [hbigL]
            obtain ⟨v, sv, hv, hrng⟩ :=
              node_ranges b e e d lT rT
                (.node lb le loff llim lsz ld ll lr hll hlr)
                (.node rb re roff rlim rsz rd rl rr hrl hrr) rfl
            refine ⟨v, ?_, sv, ?_, ?_⟩
            · simp [lT, rT, hv]
            · exact hrng
            · exact sized_of_node b e d lT rT
                (.node lb le loff llim lsz ld ll lr hll hlr)
                (.node rb re roff rlim rsz rd rl rr hrl hrr) hsl hsr v sv hv

theorem delete_min_ranges (t : Term) (s : Shape t) (hs : Sized s) (hn : t ≠ .atom "nil") :
    ∃ (mb me : Int) (md rest : Term) (sr : Shape rest),
      «delete_min/1» t =
        .ok (.tuple #[.tuple #[.integer mb, .integer me, md], rest]) ∧
      ranges t s 0 = .tuple #[.integer mb, .integer me, md] :: ranges rest sr 0 ∧
      Sized sr := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t s with
  | ind fuel ih =>
    cases s with
    | nil =>
      exfalso
      exact hn rfl
    | node b e off lim sz d l r hl hr =>
      obtain ⟨l', r', sl', sr', hnorm, _, _, hsl, hsr, hln, _⟩ :=
        norm_sized b e off lim sz d l r hl hr hs
      cases sl' with
      | nil =>
        refine ⟨b + off, e + off, d, r', sr', ?_, ?_, hsr⟩
        · rw [«delete_min/1».eq_def]
          simp [hnorm]
        · have hflat :=
            norm_flat b e off lim sz d l r hl hr (.atom "nil") r' .nil sr' hnorm
          simpa [ranges] using hflat.symm
      | node lb le loff llim lsz ld ll lr hll hlr =>
        let lT : Term :=
          .tuple #[.integer lb, .integer le, ld, .integer loff, .integer llim, .integer lsz, ll, lr]
        have hsmall : lT.nesting < fuel := by
          have hleft := nesting_left b e off lim sz d l r
          unfold lT at ⊢
          omega
        have hnot : lT ≠ .atom "nil" := by
          intro h
          unfold lT at h
          cases h
        obtain ⟨mb, me, md, restL, srest, hdel, hrange, hsrest⟩ :=
          ih lT.nesting hsmall lT (.node lb le loff llim lsz ld ll lr hll hlr) hsl hnot rfl
        obtain ⟨balanced, sb, hb, hbr, hsb⟩ :=
          balance_ranges (b + off) (e + off) d restL r' srest sr' hsrest hsr
        refine ⟨mb, me, md, balanced, sb, ?_, ?_, hsb⟩
        · rw [«delete_min/1».eq_def]
          simp [lT, hnorm, hdel, hb]
        · unfold lT at hrange
          have hflat :=
            norm_flat b e off lim sz d l r hl hr lT r'
              (.node lb le loff llim lsz ld ll lr hll hlr) sr' hnorm
          rw [← hflat, hrange, List.cons_append, ← hbr]

theorem delete_max_ranges (t : Term) (s : Shape t) (hs : Sized s) (hn : t ≠ .atom "nil") :
    ∃ (mb me : Int) (md rest : Term) (sr : Shape rest),
      «delete_max/1» t =
        .ok (.tuple #[.tuple #[.integer mb, .integer me, md], rest]) ∧
      ranges t s 0 = ranges rest sr 0 ++ .tuple #[.integer mb, .integer me, md] :: [] ∧
      Sized sr := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t s with
  | ind fuel ih =>
    cases s with
    | nil =>
      exfalso
      exact hn rfl
    | node b e off lim sz d l r hl hr =>
      obtain ⟨l', r', sl', sr', hnorm, _, _, hsl, hsr, _, hrn⟩ :=
        norm_sized b e off lim sz d l r hl hr hs
      cases sr' with
      | nil =>
        refine ⟨b + off, e + off, d, l', sl', ?_, ?_, hsl⟩
        · rw [«delete_max/1».eq_def]
          simp [hnorm]
        · have hflat :=
            norm_flat b e off lim sz d l r hl hr l' (.atom "nil") sl' .nil hnorm
          simpa [ranges] using hflat.symm
      | node rb re roff rlim rsz rd rl rr hrl hrr =>
        let rT : Term :=
          .tuple #[.integer rb, .integer re, rd, .integer roff, .integer rlim, .integer rsz, rl, rr]
        have hsmall : rT.nesting < fuel := by
          have hright := nesting_right b e off lim sz d l r
          unfold rT at ⊢
          omega
        have hnot : rT ≠ .atom "nil" := by
          intro h
          unfold rT at h
          cases h
        obtain ⟨mb, me, md, restR, srest, hdel, hrange, hsrest⟩ :=
          ih rT.nesting hsmall rT (.node rb re roff rlim rsz rd rl rr hrl hrr) hsr hnot rfl
        obtain ⟨balanced, sb, hb, hbr, hsb⟩ :=
          balance_ranges (b + off) (e + off) d l' restR sl' srest hsl hsrest
        refine ⟨mb, me, md, balanced, sb, ?_, ?_, hsb⟩
        · rw [«delete_max/1».eq_def]
          simp [rT, hnorm, hdel, hb]
        · unfold rT at hrange
          have hflat :=
            norm_flat b e off lim sz d l r hl hr l' rT sl'
              (.node rb re roff rlim rsz rd rl rr hrl hrr) hnorm
          have hjoin :=
            nest_cons (ranges l' sl' 0) (ranges restR srest 0) []
              (.tuple #[.integer (b + off), .integer (e + off), d])
              (.tuple #[.integer mb, .integer me, md])
          rw [← hflat, hrange, ← hjoin, ← hbr]

theorem glue_ranges (l r : Term) (hl : Shape l) (hr : Shape r) (hsl : Sized hl) (hsr : Sized hr) :
    ∃ v, ∃ sv : Shape v,
      «glue/2» l r = .ok v ∧
      ranges v sv 0 = ranges l hl 0 ++ ranges r hr 0 ∧
      Sized sv := by
  cases hl with
  | nil =>
    rw [«glue/2».eq_def]
    refine ⟨r, hr, ?_, ?_, hsr⟩
    · simp
    · simp [ranges]
  | node lb le loff llim lsz ld ll lr hll hlr =>
    let lT : Term :=
      .tuple #[.integer lb, .integer le, ld, .integer loff, .integer llim, .integer lsz, ll, lr]
    cases hr with
    | nil =>
      rw [«glue/2».eq_def]
      refine ⟨lT, .node lb le loff llim lsz ld ll lr hll hlr, ?_, ?_, hsl⟩
      · simp [lT]
      · simp [lT, ranges, List.append_nil]
    | node rb re roff rlim rsz rd rl rr hrl hrr =>
      let rT : Term :=
        .tuple #[.integer rb, .integer re, rd, .integer roff, .integer rlim, .integer rsz, rl, rr]
      rw [«glue/2».eq_def]
      simp [size_spec (.node lb le loff llim lsz ld ll lr hll hlr),
        size_spec (.node rb re roff rlim rsz rd rl rr hrl hrr), sizeVal, «>/2_integers»]
      by_cases hbig : rsz < lsz
      · simp [hbig]
        have hnot : lT ≠ .atom "nil" := by
          intro h
          unfold lT at h
          cases h
        obtain ⟨mb, me, md, restL, srest, hdel, hrange, hsrest⟩ :=
          delete_max_ranges lT (.node lb le loff llim lsz ld ll lr hll hlr) hsl hnot
        obtain ⟨v, sv, hv, hrng, hvs⟩ :=
          balance_ranges mb me md restL rT srest
            (.node rb re roff rlim rsz rd rl rr hrl hrr) hsrest hsr
        refine ⟨v, ?_, sv, ?_, hvs⟩
        · simp [lT, rT, hdel, hv]
        · rw [hrng]
          have hjoin :
              (ranges restL srest 0 ++ .tuple #[.integer mb, .integer me, md] :: []) ++
                  ranges rT (.node rb re roff rlim rsz rd rl rr hrl hrr) 0 =
                ranges restL srest 0 ++ .tuple #[.integer mb, .integer me, md] ::
                  ranges rT (.node rb re roff rlim rsz rd rl rr hrl hrr) 0 := by
            simp [List.append_assoc]
          unfold lT at hrange
          rw [← hjoin, hrange]
      · simp [hbig]
        have hnot : rT ≠ .atom "nil" := by
          intro h
          unfold rT at h
          cases h
        obtain ⟨mb, me, md, restR, srest, hdel, hrange, hsrest⟩ :=
          delete_min_ranges rT (.node rb re roff rlim rsz rd rl rr hrl hrr) hsr hnot
        obtain ⟨v, sv, hv, hrng, hvs⟩ :=
          balance_ranges mb me md lT restR
            (.node lb le loff llim lsz ld ll lr hll hlr) srest hsl hsrest
        refine ⟨v, ?_, sv, ?_, hvs⟩
        · simp [lT, rT, hdel, hv]
        · unfold rT at hrange
          rw [hrng, ← hrange]

theorem merge_ranges (l r : Term) (hl : Shape l) (hr : Shape r) (hsl : Sized hl) (hsr : Sized hr) :
    ∃ v, ∃ sv : Shape v,
      «merge/2» l r = .ok v ∧
      ranges v sv 0 = ranges l hl 0 ++ ranges r hr 0 ∧
      Sized sv := by
  induction hfuel : l.nesting + r.nesting using Nat.strongRecOn generalizing l r hl hr with
  | ind fuel ih =>
    cases hl with
    | nil =>
      rw [«merge/2».eq_def]
      refine ⟨r, hr, ?_, ?_, hsr⟩
      · simp
      · simp [ranges]
    | node lb le loff llim lsz ld ll lr hll hlr =>
      let lT : Term :=
        .tuple #[.integer lb, .integer le, ld, .integer loff, .integer llim, .integer lsz, ll, lr]
      cases hr with
      | nil =>
        rw [«merge/2».eq_def]
        refine ⟨lT, .node lb le loff llim lsz ld ll lr hll hlr, ?_, ?_, hsl⟩
        · simp [lT]
        · simp [lT, ranges, List.append_nil]
      | node rb re roff rlim rsz rd rl rr hrl hrr =>
        let rT : Term :=
          .tuple #[.integer rb, .integer re, rd, .integer roff, .integer rlim, .integer rsz, rl, rr]
        rw [«merge/2».eq_def]
        simp [size_spec (.node lb le loff llim lsz ld ll lr hll hlr),
          size_spec (.node rb re roff rlim rsz rd rl rr hrl hrr), sizeVal, «*/2_integers», «</2_integers»]
        by_cases hbigR : 3 * lsz < rsz
        · simp [hbigR]
          obtain ⟨rl', rr', srl, srr, hnorm, _, _, hsrl, hsrr, hln, _⟩ :=
            norm_sized rb re roff rlim rsz rd rl rr hrl hrr hsr
          have hsmall : lT.nesting + rl'.nesting < fuel := by
            have hleft := nesting_left rb re roff rlim rsz rd rl rr
            have hsum : lT.nesting + rT.nesting = fuel := hfuel
            unfold lT at ⊢
            unfold lT rT at hsum
            omega
          obtain ⟨merged, sm, hm, hmr, hsm⟩ :=
            ih (lT.nesting + rl'.nesting) hsmall lT rl'
              (.node lb le loff llim lsz ld ll lr hll hlr) srl hsl hsrl rfl
          obtain ⟨v, sv, hv, hrng, hvs⟩ :=
            balance_ranges (rb + roff) (re + roff) rd merged rr' sm srr hsm hsrr
          refine ⟨v, ?_, sv, ?_, hvs⟩
          · simp [lT, hnorm, hm, hv]
          · rw [hrng, hmr, List.append_assoc]
            have hflat :=
              norm_flat rb re roff rlim rsz rd rl rr hrl hrr rl' rr' srl srr hnorm
            simp [lT, hflat]
        · simp [hbigR, «*/2_integers», «</2_integers»]
          by_cases hbigL : 3 * rsz < lsz
          · simp [hbigL]
            obtain ⟨ll', lr', sll, slr, hnorm, _, _, hsll, hslr, _, hrn⟩ :=
              norm_sized lb le loff llim lsz ld ll lr hll hlr hsl
            have hsmall : lr'.nesting + rT.nesting < fuel := by
              have hright := nesting_right lb le loff llim lsz ld ll lr
              have hsum : lT.nesting + rT.nesting = fuel := hfuel
              unfold rT at ⊢
              unfold lT rT at hsum
              omega
            obtain ⟨merged, sm, hm, hmr, hsm⟩ :=
              ih (lr'.nesting + rT.nesting) hsmall lr' rT slr
                (.node rb re roff rlim rsz rd rl rr hrl hrr) hslr hsr rfl
            obtain ⟨v, sv, hv, hrng, hvs⟩ :=
              balance_ranges (lb + loff) (le + loff) ld ll' merged sll sm hsll hsm
            refine ⟨v, ?_, sv, ?_, hvs⟩
            · simp [rT, hnorm, hm, hv]
            · rw [hrng, hmr]
              have hflat :=
                norm_flat lb le loff llim lsz ld ll lr hll hlr ll' lr' sll slr hnorm
              have hre :
                  ranges ll' sll 0 ++
                      .tuple #[.integer (lb + loff), .integer (le + loff), ld] ::
                        (ranges lr' slr 0 ++
                          ranges rT (.node rb re roff rlim rsz rd rl rr hrl hrr) 0) =
                    (ranges ll' sll 0 ++
                        .tuple #[.integer (lb + loff), .integer (le + loff), ld] ::
                          ranges lr' slr 0) ++
                      ranges rT (.node rb re roff rlim rsz rd rl rr hrl hrr) 0 := by
                simp [List.append_assoc, List.singleton_append]
              rw [hre, hflat]
          · simp [hbigL]
            obtain ⟨v, sv, hv, hrng, hvs⟩ :=
              glue_ranges lT rT
                (.node lb le loff llim lsz ld ll lr hll hlr)
                (.node rb re roff rlim rsz rd rl rr hrl hrr) hsl hsr
            refine ⟨v, ?_, sv, ?_, hvs⟩
            · simp [lT, rT, hv]
            · exact hrng

theorem span_edit (p n b e : Int) (d lv rv : Term) (slv : Shape lv) (srv : Shape rv)
    (hsl : Sized slv) (hsr : Sized srv) (xs ys : List Term)
    (hlrange : ranges lv slv 0 = deleteMove p n xs)
    (hrrange : ranges rv srv 0 = deleteMove p n ys) :
    ∃ v, ∃ sv : Shape v,
      (if b = e then
          «link/5» (.integer (adjPos p n b)) (.integer (adjPos p n e)) d lv rv
        else if adjPos p n e ≤ adjPos p n b then «merge/2» lv rv
        else «link/5» (.integer (adjPos p n b)) (.integer (adjPos p n e)) d lv rv) =
        .ok v ∧
      ranges v sv 0 =
        deleteMove p n (xs ++ .tuple #[.integer b, .integer e, d] :: ys) ∧
      Sized sv := by
  by_cases hpoint : b = e
  · subst hpoint
    obtain ⟨v, sv, hv, hrng, hsv⟩ :=
      link_ranges (adjPos p n b) (adjPos p n b) d lv rv slv srv hsl hsr
    refine ⟨v, sv, ?_, ?_, hsv⟩
    · simp [hv]
    · rw [hrng, hlrange, hrrange, delete_keep p n b b d xs ys rfl]
  · by_cases hclosed : adjPos p n e ≤ adjPos p n b
    · simp [hpoint, hclosed]
      obtain ⟨v, sv, hv, hrng, hsv⟩ := merge_ranges lv rv slv srv hsl hsr
      refine ⟨v, hv, sv, ?_, hsv⟩
      rw [hrng, hlrange, hrrange, delete_drop p n b e d xs ys hpoint hclosed]
    · simp [hpoint, hclosed]
      obtain ⟨v, sv, hv, hrng, hsv⟩ :=
        link_ranges (adjPos p n b) (adjPos p n e) d lv rv slv srv hsl hsr
      refine ⟨v, hv, sv, ?_, hsv⟩
      rw [hrng, hlrange, hrrange, delete_open p n b e d xs ys hpoint hclosed]


theorem dg_core (b e off lim sz : Int) (d l r l' r' : Term) (hl : Shape l) (hr : Shape r)
    (sl' : Shape l') (sr' : Shape r') (p n : Int) (hn : 0 ≤ n) (fuel : Nat)
    (hsl' : Sized sl') (hsr' : Sized sr') (hol' : Ordered l' sl' 0) (hor' : Ordered r' sr' 0)
    (hrightOrd : Ordered r hr off) (hminr : optGe (b + off) (minB r hr off))
    (hbelow : ¬ lim + off < p)
    (hnorm : «norm/1»
        (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
      .ok (.tuple #[.integer (b + off), .integer (e + off), d, .integer 0, .integer (lim + off),
        .integer sz, l', r']))
    (hrR : ranges r' sr' 0 = ranges r hr off)
    (hsrc : ranges l' sl' 0 ++ .tuple #[.integer (b + off), .integer (e + off), d] ::
        ranges r' sr' 0 =
      ranges (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
        (.node b e off lim sz d l r hl hr) 0)
    (hln : l'.nesting < fuel) (hrn : r'.nesting < fuel)
    (ih : ∀ (m : Nat), m < fuel → ∀ (t : Term) (s : Shape t) (p' n' : Int),
      0 ≤ n' → Ordered t s 0 → Sized s → t.nesting = m →
      ∃ v, ∃ sv : Shape v,
        «dg/3» t (.integer p') (.integer n') = .ok v ∧
        ranges v sv 0 = deleteMove p' n' (ranges t s 0) ∧ Sized sv) :
    ∃ v, ∃ sv : Shape v,
      «dg/3» (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
          (.integer p) (.integer n) = .ok v ∧
      ranges v sv 0 = deleteMove p n
          (ranges (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
            (.node b e off lim sz d l r hl hr) 0) ∧
      Sized sv := by
  obtain ⟨lv, slv, hlv, hlrange, hslv⟩ := ih l'.nesting hln l' sl' p n hn hol' hsl' rfl
  by_cases hslide : p + n ≤ b + off
  · have hminR : ∀ m, minB r hr off = some m → p + n ≤ m := by
      intro m hm
      have hge : b + off ≤ m := by simp [optGe, hm] at hminr; exact hminr
      omega
    have hmoved := deleteMove_slide hr off p n hn hrightOrd hminR
    obtain ⟨rv, srv, hsh, hrng⟩ := shift_ranges sr' (-n) 0
    have hsrv : Sized srv := sized_shift sr' (-n) hsr' rv srv hsh
    have hright : ranges rv srv 0 = deleteMove p n (ranges r' sr' 0) := by
      rw [hrng, ranges_base_add, hrR]
      exact hmoved.symm
    obtain ⟨v, sv, hv, hrngV, hsv⟩ :=
      span_edit p n (b + off) (e + off) d lv rv slv srv hslv hsrv
        (ranges l' sl' 0) (ranges r' sr' 0) hlrange hright
    refine ⟨v, sv, ?_, ?_, hsv⟩
    · rw [«dg/3».eq_def]
      simp [«+/2_integers», «</2_integers», hbelow, hnorm, hlv, «>=/2_integers», hslide,
        «-/1_integer», hsh, «>/2_integers», «-/2_integers», «==/2_integers», max_int, pure_eq_ok]
      by_cases hgtB : p < b + off
      · simp [hgtB]
        have hB : max p ((b + off) - n) = adjPos p n (b + off) := by
          have hc := adj_code (b + off) p n
          simp [hgtB] at hc
          exact hc
        by_cases hgtE : p < e + off
        · simp [hgtE]
          have hE : max p ((e + off) - n) = adjPos p n (e + off) := by
            have hc := adj_code (e + off) p n
            simp [hgtE] at hc
            exact hc
          simp [hB, hE, «>=/2_integers»]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            first
            | exfalso; omega
            | simp [hpoint, hsum] at hv ⊢; simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off)
            · simp [hpoint, hneq, hclosed] at hv ⊢
              simp [hv]
            · simp [hpoint, hneq, hclosed] at hv ⊢
              simp [hv]
        · simp [hgtE]
          have hE : adjPos p n (e + off) = e + off := by
            have hle : e + off ≤ p := by omega
            simp [adjPos, hle]
          simp [hB, hE, «>=/2_integers»]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            first
            | exfalso; omega
            | simp [hpoint, hsum] at hv ⊢; simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hcmp : e + off ≤ adjPos p n (b + off)
            · have hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hE] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
            · have hclosed : ¬ adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hE] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
      · simp [hgtB]
        have hB : adjPos p n (b + off) = b + off := by
          have hle : b + off ≤ p := by omega
          simp [adjPos, hle]
        by_cases hgtE : p < e + off
        · simp [hgtE]
          have hE : max p ((e + off) - n) = adjPos p n (e + off) := by
            have hc := adj_code (e + off) p n
            simp [hgtE] at hc
            exact hc
          simp [hB, hE, «>=/2_integers»]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            first
            | exfalso; omega
            | simp [hpoint, hsum] at hv ⊢; simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hcmp : adjPos p n (e + off) ≤ b + off
            · have hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hB] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
            · have hclosed : ¬ adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hB] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
        · simp [hgtE]
          have hE : adjPos p n (e + off) = e + off := by
            have hle : e + off ≤ p := by omega
            simp [adjPos, hle]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            simp [hpoint, hsum, hB, hE] at hv ⊢
            simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hcmp : e ≤ b
            · have hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                rw [hB, hE]
                omega
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
            · have hclosed : ¬ adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                rw [hB, hE]
                intro hle
                exact hcmp (by omega)
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
    · rw [hrngV, hsrc]
  · obtain ⟨rv, srv, hrv, hrrange, hsrv⟩ := ih r'.nesting hrn r' sr' p n hn hor' hsr' rfl
    obtain ⟨v, sv, hv, hrngV, hsv⟩ :=
      span_edit p n (b + off) (e + off) d lv rv slv srv hslv hsrv
        (ranges l' sl' 0) (ranges r' sr' 0) hlrange hrrange
    refine ⟨v, sv, ?_, ?_, hsv⟩
    · rw [«dg/3».eq_def]
      simp [«+/2_integers», «</2_integers», hbelow, hnorm, hlv, «>=/2_integers», hslide, hrv,
        «>/2_integers», «-/2_integers», «==/2_integers», max_int, pure_eq_ok]
      by_cases hgtB : p < b + off
      · simp [hgtB]
        have hB : max p ((b + off) - n) = adjPos p n (b + off) := by
          have hc := adj_code (b + off) p n
          simp [hgtB] at hc
          exact hc
        by_cases hgtE : p < e + off
        · simp [hgtE]
          have hE : max p ((e + off) - n) = adjPos p n (e + off) := by
            have hc := adj_code (e + off) p n
            simp [hgtE] at hc
            exact hc
          simp [hB, hE, «>=/2_integers»]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            first
            | exfalso; omega
            | simp [hpoint, hsum] at hv ⊢; simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off)
            · simp [hpoint, hneq, hclosed] at hv ⊢
              simp [hv]
            · simp [hpoint, hneq, hclosed] at hv ⊢
              simp [hv]
        · simp [hgtE]
          have hE : adjPos p n (e + off) = e + off := by
            have hle : e + off ≤ p := by omega
            simp [adjPos, hle]
          simp [hB, hE, «>=/2_integers»]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            first
            | exfalso; omega
            | simp [hpoint, hsum] at hv ⊢; simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hcmp : e + off ≤ adjPos p n (b + off)
            · have hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hE] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
            · have hclosed : ¬ adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hE] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
      · simp [hgtB]
        have hB : adjPos p n (b + off) = b + off := by
          have hle : b + off ≤ p := by omega
          simp [adjPos, hle]
        by_cases hgtE : p < e + off
        · simp [hgtE]
          have hE : max p ((e + off) - n) = adjPos p n (e + off) := by
            have hc := adj_code (e + off) p n
            simp [hgtE] at hc
            exact hc
          simp [hB, hE, «>=/2_integers»]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            first
            | exfalso; omega
            | simp [hpoint, hsum] at hv ⊢; simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hcmp : adjPos p n (e + off) ≤ b + off
            · have hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hB] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
            · have hclosed : ¬ adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                simpa [hB] using hcmp
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
        · simp [hgtE]
          have hE : adjPos p n (e + off) = e + off := by
            have hle : e + off ≤ p := by omega
            simp [adjPos, hle]
          by_cases hpoint : b = e
          · have hsum : b + off = e + off := by omega
            simp [hpoint, hsum, hB, hE] at hv ⊢
            simp [hv]
          · have hneq : ¬ b + off = e + off := by omega
            by_cases hcmp : e ≤ b
            · have hclosed : adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                rw [hB, hE]
                omega
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
            · have hclosed : ¬ adjPos p n (e + off) ≤ adjPos p n (b + off) := by
                rw [hB, hE]
                intro hle
                exact hcmp (by omega)
              simp [hpoint, hneq, hcmp, hclosed] at hv ⊢
              simpa [hE, hB] using hv
    · rw [hrngV, hsrc]

theorem dg_ranges (t : Term) (s : Shape t) (p n : Int) (hn : 0 ≤ n) (ho : Ordered t s 0)
    (hs : Sized s) :
    ∃ v, ∃ sv : Shape v,
      «dg/3» t (.integer p) (.integer n) = .ok v ∧
      ranges v sv 0 = deleteMove p n (ranges t s 0) ∧
      Sized sv := by
  induction hfuel : t.nesting using Nat.strongRecOn generalizing t s p n with
  | ind fuel ih =>
    cases s with
    | nil =>
      refine ⟨.atom "nil", .nil, ?_, ?_, ?_⟩
      · rw [«dg/3».eq_def]
        rfl
      · simp [ranges, deleteMove]
      · unfold Sized
        trivial
    | node b e off lim sz d l r hl hr =>
      by_cases hbelow : lim + off < p
      · refine ⟨.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r],
          .node b e off lim sz d l r hl hr, ?_, ?_, hs⟩
        · rw [«dg/3».eq_def]
          simp [«+/2_integers», «</2_integers», hbelow]
        · have hlim :
              limAt (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
                (.node b e off lim sz d l r hl hr) 0 < p := by
            simp [limAt]
            exact hbelow
          exact (deleteMove_still (.node b e off lim sz d l r hl hr) 0 p n ho hlim).symm
      · have hsNode := hs
        unfold Sized at hs
        have ho0 := ho
        simp [Ordered] at ho0
        obtain ⟨_, _, _, hminr, _, _, hol, hor⟩ := ho0
        by_cases hoff : off = 0
        · subst hoff
          have hln : l.nesting < fuel := by
            have hleft := nesting_left b e 0 lim sz d l r
            omega
          have hrn : r.nesting < fuel := by
            have hright := nesting_right b e 0 lim sz d l r
            omega
          have hnorm : «norm/1»
              (.tuple #[.integer b, .integer e, d, .integer 0, .integer lim, .integer sz, l, r]) =
              .ok (.tuple #[.integer (b + 0), .integer (e + 0), d, .integer 0, .integer (lim + 0),
                .integer sz, l, r]) := by
            simpa [Int.add_zero] using norm_zero b e lim sz d l r
          have hrR : ranges r hr 0 = ranges r hr 0 := rfl
          have hsrc : ranges l hl 0 ++ .tuple #[.integer (b + 0), .integer (e + 0), d] ::
              ranges r hr 0 =
              ranges (.tuple #[.integer b, .integer e, d, .integer 0, .integer lim, .integer sz, l, r])
                (.node b e 0 lim sz d l r hl hr) 0 := by
            simp [ranges, Int.add_zero, List.singleton_append]
          exact dg_core b e 0 lim sz d l r l r hl hr hl hr p n hn fuel
            hs.2.2.2.1 hs.2.2.2.2 hol hor hor hminr hbelow hnorm hrR hsrc hln hrn ih
        · have holK : Ordered l hl (0 + off) := by simpa [Int.zero_add] using hol
          have horK : Ordered r hr (0 + off) := by simpa [Int.zero_add] using hor
          obtain ⟨l', sl', hls, hol', hlR, hln0⟩ := shift_ordered hl off 0 holK
          obtain ⟨r', sr', hrs, hor', hrR0, hrn0⟩ := shift_ordered hr off 0 horK
          have hrR : ranges r' sr' 0 = ranges r hr off := by simpa [Int.zero_add] using hrR0
          have hsl' : Sized sl' := sized_shift hl off hs.2.2.2.1 l' sl' hls
          have hsr' : Sized sr' := sized_shift hr off hs.2.2.2.2 r' sr' hrs
          have hln : l'.nesting < fuel := by
            have hleft := nesting_left b e off lim sz d l r
            omega
          have hrn : r'.nesting < fuel := by
            have hright := nesting_right b e off lim sz d l r
            omega
          have hnorm : «norm/1»
              (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r]) =
              .ok (.tuple #[.integer (b + off), .integer (e + off), d, .integer 0,
                .integer (lim + off), .integer sz, l', r']) := by
            rw [«norm/1».eq_def]
            simp [hoff, «+/2_integers», hls, hrs]
          have hsrc : ranges l' sl' 0 ++ .tuple #[.integer (b + off), .integer (e + off), d] ::
              ranges r' sr' 0 =
              ranges (.tuple #[.integer b, .integer e, d, .integer off, .integer lim, .integer sz, l, r])
                (.node b e off lim sz d l r hl hr) 0 := by
            simp [ranges, hlR, hrR]
          exact dg_core b e off lim sz d l r l' r' hl hr sl' sr' p n hn fuel
            hsl' hsr' hol' hor' hor hminr hbelow hnorm hrR hsrc hln hrn ih

def markDelete (p n : Int) : List Term → List Term
  | [] => []
  | x :: xs =>
    match isSpan x with
    | some (s, e, d) =>
      .tuple #[.integer (adjPos p n s), .integer (adjPos p n e), d,
        if s = e then .atom "true" else .atom "false"] :: markDelete p n xs
    | none => x :: markDelete p n xs

theorem adj_eval (x p n : Int) :
    «adj/3» (.integer x) (.integer p) (.integer n) = .ok (.integer (adjPos p n x)) := by
  rw [«adj/3».eq_def]
  simp [«=</2_integers», «+/2_integers», «>=/2_integers», «-/2_integers», pure_eq_ok, adjPos]
  by_cases hx : x ≤ p <;> simp [hx]
  by_cases hge : p + n ≤ x <;> simp [hge]

theorem map_delete_spec (xs : List Term) (p n : Int)
    (hspan : ∀ x ∈ xs, ∃ s e d, x = .tuple #[.integer s, .integer e, d]) :
    «map_delete/3» (Term.list xs) (.integer p) (.integer n) =
      .ok (Term.list (markDelete p n xs)) := by
  induction xs with
  | nil =>
    rw [«map_delete/3».eq_def]
    simp [markDelete, pure_eq_ok]
  | cons x xs ih =>
    rcases hspan x (by simp) with ⟨s, e, d, rfl⟩
    have htail : ∀ y ∈ xs, ∃ s e d, y = .tuple #[.integer s, .integer e, d] := by
      intro y hy
      exact hspan y (by simp [hy])
    have ih := ih htail
    rw [Term.list_cons, «map_delete/3».eq_def]
    simp [adj_eval, «==/2_integers», ih, markDelete, isSpan, spanOf, pure_eq_ok, Term.list_cons]

theorem drop_marked (xs : List Term) (p n : Int)
    (hspan : ∀ x ∈ xs, ∃ s e d, x = .tuple #[.integer s, .integer e, d]) :
    «drop_closed/1» (Term.list (markDelete p n xs)) =
      .ok (Term.list (deleteMove p n xs)) := by
  induction xs with
  | nil =>
    rw [«drop_closed/1».eq_def]
    simp [markDelete, deleteMove, pure_eq_ok]
  | cons x xs ih =>
    rcases hspan x (by simp) with ⟨s, e, d, rfl⟩
    have htail : ∀ y ∈ xs, ∃ s e d, y = .tuple #[.integer s, .integer e, d] := by
      intro y hy
      exact hspan y (by simp [hy])
    have ih := ih htail
    rw [«drop_closed/1».eq_def]
    simp [markDelete, isSpan, spanOf, Term.list_cons, «>=/2_integers», «not/1», andAlso_ite, ih,
      deleteMove, pure_eq_ok]
    by_cases hpoint : s = e <;> by_cases hdrop : adjPos p n e ≤ adjPos p n s <;>
      simp [hpoint, hdrop, Term.list_cons, deleteMove, isSpan, spanOf]

theorem delete_model (xs : List Term) (p n : Int) (hn : n ≠ 0)
    (hspan : ∀ x ∈ xs, ∃ s e d, x = .tuple #[.integer s, .integer e, d]) :
    «delete_ranges/3» (Term.list xs) (.integer p) (.integer n) =
      .ok (Term.list (deleteMove p n xs)) := by
  rw [«delete_ranges/3».eq_def]
  simp [hn, map_delete_spec xs p n hspan, drop_marked xs p n hspan]

theorem delete_from (tree : Term) (p n : Int)
    (htree : «tree?/1» tree = .ok (.atom "true")) (hn : 0 ≤ n) :
    «delete_agrees:ensures/3» tree (.integer p) (.integer n) = .ok (.atom "true") := by
  unfold «tree?/1» at htree
  obtain ⟨v, hv, hneq⟩ := (bind_eq_ok _ _ _).1 htree
  obtain ⟨sh, ho, _, hs⟩ := ordered_of_check tree 0 v hv ((not_error v).1 hneq)
  by_cases hzero : n = 0
  · subst hzero
    simp [«delete_agrees:ensures/3», Elixir.Compos.Core.Itree.«delete_gap/3», «delete_ranges/3»,
      to_list_ranges tree sh, pure_eq_ok, «==/2_self»]
  · obtain ⟨edited, sed, hed, hr, _⟩ := dg_ranges tree sh p n hn ho hs
    have hmodel := delete_model (ranges tree sh 0) p n hzero (ranges_span sh 0)
    simp [«delete_agrees:ensures/3», Elixir.Compos.Core.Itree.«delete_gap/3», hzero, hed,
      to_list_ranges edited sed, to_list_ranges tree sh, hr]
    rw [hmodel]
    simp [«==/2_self»]

theorem delete_holds (tree pos len : Term)
    (requires : «delete_agrees:requires/3» tree pos len = .ok (.atom "true")) :
    «delete_agrees:ensures/3» tree pos len = .ok (.atom "true") := by
  simp [«delete_agrees:requires/3», andAlso_eq_true] at requires
  cases pos <;> simp [«is_integer/1», «>=/2_integers»] at requires
  rename_i p
  cases len <;> simp [«is_integer/1», «>=/2_integers»] at requires
  rename_i n
  rcases requires with ⟨⟨htree, _⟩, hn⟩
  exact delete_from tree p n htree hn

theorem insert_from (tree : Term) (p n : Int) (rearB : Bool)
    (htree : «tree?/1» tree = .ok (.atom "true")) :
    «insert_agrees:ensures/4» tree (.integer p) (.integer n)
        (if rearB then .atom "true" else .atom "false") =
      .ok (.atom "true") := by
  unfold «tree?/1» at htree
  obtain ⟨v, hv, hneq⟩ := (bind_eq_ok _ _ _).1 htree
  obtain ⟨sh, ho, _⟩ := ordered_of_check tree 0 v hv ((not_error v).1 hneq)
  by_cases hn : n = 0
  · subst hn
    simp [«insert_agrees:ensures/4», «insert_gap/4», «insert_ranges/4»,
      to_list_ranges tree sh, pure_eq_ok, «==/2_self»]
  · obtain ⟨edited, sed, hed, hr⟩ := ig_ranges tree sh p n rearB ho
    have hmodel := map_insert_spec (ranges tree sh 0) p n rearB (ranges_span sh 0)
    simp [«insert_agrees:ensures/4», «insert_gap/4», «insert_ranges/4», hn, hed,
      to_list_ranges edited sed, to_list_ranges tree sh, hmodel, hr, «==/2_self»]

theorem insert_holds (tree pos len rear : Term)
    (requires : «insert_agrees:requires/4» tree pos len rear = .ok (.atom "true")) :
    «insert_agrees:ensures/4» tree pos len rear = .ok (.atom "true") := by
  simp [«insert_agrees:requires/4», andAlso_eq_true] at requires
  cases pos <;> simp [«is_integer/1», «>=/2_integers»] at requires
  rename_i p
  cases len <;> simp [«is_integer/1», «>=/2_integers»] at requires
  rename_i n
  cases rear <;> simp [«is_boolean/1»] at requires
  rename_i flag
  by_cases htrue : flag = "true"
  · subst htrue
    simp at requires
    rcases requires with ⟨⟨htree, _⟩, _⟩
    exact insert_from tree p n true htree
  · by_cases hfalse : flag = "false"
    · subst hfalse
      simp at requires
      rcases requires with ⟨⟨htree, _⟩, _⟩
      exact insert_from tree p n false htree
    · simp [htrue, hfalse] at requires

theorem query_holds (tree start stop : Term)
    (requires : «query_agrees:requires/3» tree start stop = .ok (.atom "true")) :
    «query_agrees:ensures/3» tree start stop = .ok (.atom "true") := by
  simp [«query_agrees:requires/3», andAlso_eq_true] at requires
  cases start <;> simp [«is_integer/1»] at requires
  rename_i s
  cases stop <;> simp [«is_integer/1»] at requires
  rename_i stopn
  obtain ⟨v, hv, hneq⟩ := (bind_eq_ok _ _ _).1 requires
  obtain ⟨sh, ho, _⟩ := ordered_of_check tree 0 v hv ((not_error v).1 hneq)
  have hq := query_eq tree sh s stopn ho
  have hlist := to_list_ranges tree sh
  have hmodel := query_ranges_spec (ranges tree sh 0) s stopn (ranges_span sh 0)
  simp [«query_agrees:ensures/3», hq, hlist, hmodel, «==/2_self»]

end Elixir.Compos.ItreeLawsTest
