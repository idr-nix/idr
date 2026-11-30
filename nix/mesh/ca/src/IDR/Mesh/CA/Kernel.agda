{-# OPTIONS --safe --erasure #-}

-- What an instance of an Envoy egress does with the CA that the service's
-- instances share as the mesh value ca, from facts that the Haskell side
-- gathers. The value lists CAs, the current one at position 0. Each CA but the
-- oldest has a cross-certificate, signed by an older listed CA, its signer.
module IDR.Mesh.CA.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _<_)

infixr 6 _&&_
_&&_ : Bool → Bool → Bool
true && b = b
false && _ = false

length : {A : Set} → List A → Nat
length [] = zero
length (_ ∷ xs) = suc (length xs)

map : {A B : Set} → (A → B) → List A → List B
map f [] = []
map f (x ∷ xs) = f x ∷ map f xs

-- Lineage ---------------------------------------------------------------------

-- By position, each CA's signer but the oldest's, counted from the CA after
-- it: 0 is the next one. n signers describe n + 1 CAs.
Lineage : Set
Lineage = List Nat

-- Each signer is one of the CAs after it.
valid : Lineage → Bool
valid [] = true
valid (s ∷ ss) = (s < suc (length ss)) && valid ss

-- The positions of the cross-certificates that follow a certificate issued by
-- the CA at position i: its own, then its signer's, and so on to the oldest
-- CA, which has none.
chain : Lineage → Nat → List Nat
chain [] _ = []
chain (s ∷ ss) zero = zero ∷ map suc (chain ss s)
chain (_ ∷ ss) (suc i) = map suc (chain ss i)

-- The position of the signer of the CA at position i.
signerOf : Lineage → Nat → Nat
signerOf [] _ = zero
signerOf (s ∷ _) zero = suc s
signerOf (_ ∷ ss) (suc i) = suc (signerOf ss i)

-- A new current CA, signed by the CA now at position i.
extend : Lineage → Nat → Lineage
extend ss i = i ∷ ss

-- Decisions -------------------------------------------------------------------

data Stored : Set where
  missing : Stored
  corrupt : Stored
  present : (generation : Nat) → Lineage → Stored

-- How the instance holds a listed CA, with its key in its own state: under
-- the passphrase it has now, or under another one.
data Holding : Set where
  notHeld heldSame heldOther : Holding

record Facts : Set where
  constructor facts
  field
    stored : Stored
    -- The generation of the value that the instance last adopted.
    adopted : Maybe Nat
    -- Its passphrase opens a key of the current CA in the value.
    opensCurrent : Bool
    -- By position.
    holdings : List Holding
    -- The current CA expires within a year, or may not sign for a name that
    -- the service has a certificate for.
    expiring : Bool
    -- Every reporting instance relies on the current CA.
    relied : Bool

open Facts

data Action : Set where
  -- etcd lost the value, it is corrupt, or etcd went back to an older one:
  -- propose the adopted value again, and issue with a held CA meanwhile.
  proposeAdopted : Action
  -- No value and none adopted: propose the held CA, or a new one, as the first.
  bootstrap : Action
  -- A corrupt value and none adopted: propose the held CA, or a new one, in
  -- its place.
  repair : Action
  -- Row 1: issue with the current CA, and propose the value without the older
  -- CAs, or with the current CA's key under this passphrase too.
  maintain : (remove rekey : Bool) → Action
  -- Rows 2 and 3: propose a new CA signed by the CA at this position, and
  -- issue with that CA until the value changes.
  rotate : (signer : Nat) → Action
  -- Row 4: issue with the CA at this position until this instance gets the
  -- newer passphrase.
  wait : (issuer : Nat) → Action
  -- Row 5: no listed CA; issue with a CA of its own, which applications reject.
  unlisted : Action

holdingAt : List Holding → Nat → Holding
holdingAt [] _ = notHeld
holdingAt (h ∷ _) zero = h
holdingAt (_ ∷ hs) (suc i) = holdingAt hs i

data Found : Set where
  found : Nat → Holding → Found

pick : Holding → Nat → Maybe Found → Maybe Found
pick notHeld _ rest = rest
pick heldSame p _ = just (found p heldSame)
pick heldOther p _ = just (found p heldOther)

-- The first of b positions from p on whose CA the instance holds.
search : List Holding → Nat → Nat → Maybe Found
search _ zero _ = nothing
search hs (suc b) p = pick (holdingAt hs p) p (search hs b (suc p))

-- Without the current CA: the newest older listed CA that the instance holds.
fromOlder : Maybe Found → Action
fromOlder (just (found i heldOther)) = rotate i
fromOlder (just (found i heldSame)) = wait i
fromOlder (just (found _ notHeld)) = unlisted
fromOlder nothing = unlisted

-- Its passphrase opens the current CA.
opened : (expiring removable : Bool) → Action
opened true _ = rotate zero
opened false removable = maintain removable false

-- It holds the current CA under its passphrase, which opens none of its keys.
heldCurrent : (expiring removable : Bool) → Action
heldCurrent true _ = rotate zero
heldCurrent false removable = maintain removable true

-- Its passphrase opens none of the current CA's keys. One that differs from
-- the passphrase it holds a CA under is newer.
closed : (expiring removable : Bool) → Holding → Maybe Found → Action
closed e removable heldSame _ = heldCurrent e removable
closed _ _ heldOther _ = rotate zero
closed _ _ notHeld older = fromOlder older

-- Rows 1 to 5.
row : (opens expiring removable : Bool) → Holding → Maybe Found → Action
row true e removable _ _ = opened e removable
row false e removable h older = closed e removable h older

-- The stored value has a lower generation than the adopted one.
behind : Maybe Nat → Nat → Bool
behind nothing _ = false
behind (just a) g = g < a

nonEmpty : Lineage → Bool
nonEmpty [] = false
nonEmpty (_ ∷ _) = true

listed : Facts → Lineage → Action
listed f ss =
  row (opensCurrent f) (expiring f) (relied f && nonEmpty ss) (holdingAt (holdings f) zero)
    (search (holdings f) (length ss) (suc zero))

current : Facts → Lineage → Bool → Action
current _ _ true = proposeAdopted
current f ss false = listed f ss

start : Facts → Stored → Maybe Nat → Action
start _ missing (just _) = proposeAdopted
start _ missing nothing = bootstrap
start _ corrupt (just _) = proposeAdopted
start _ corrupt nothing = repair
start f (present g ss) a = current f ss (behind a g)

decide : Facts → Action
decide f = start f (stored f) (adopted f)

-- Properties ------------------------------------------------------------------

data ⊥ : Set where

infixr 1 _⊎_
data _⊎_ (A B : Set) : Set where
  inj₁ : A → A ⊎ B
  inj₂ : B → A ⊎ B

infixr 4 _,_
infixr 2 _×_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

private
  cong : {A B : Set} (f : A → B) {x y : A} → x ≡ y → f x ≡ f y
  cong f refl = refl

  left : ∀ a b → (a && b) ≡ true → a ≡ true
  left true _ _ = refl

  right : ∀ a b → (a && b) ≡ true → b ≡ true
  right true _ holds = holds

  plus-suc : ∀ m n → m + suc n ≡ suc (m + n)
  plus-suc zero n = refl
  plus-suc (suc m) n = cong suc (plus-suc m n)

  below-plus : ∀ p b → (p < p + suc b) ≡ true
  below-plus zero b = refl
  below-plus (suc p) b = below-plus p b

  pick-sound : ∀ x hs p rest {i h} → holdingAt hs p ≡ x →
               (rest ≡ just (found i h) → holdingAt hs i ≡ h) →
               pick x p rest ≡ just (found i h) → holdingAt hs i ≡ h
  pick-sound notHeld _ _ _ _ later eq = later eq
  pick-sound heldSame _ _ _ here _ refl = here
  pick-sound heldOther _ _ _ here _ refl = here

  pick-bound : ∀ x p rest b {i h} →
               (rest ≡ just (found i h) → (i < suc p + b) ≡ true) →
               pick x p rest ≡ just (found i h) → (i < p + suc b) ≡ true
  pick-bound notHeld p _ b later eq rewrite plus-suc p b = later eq
  pick-bound heldSame p _ b _ refl = below-plus p b
  pick-bound heldOther p _ b _ refl = below-plus p b

-- The position that a search finds holds what it says, and comes before the
-- end of the positions searched.
search-sound : ∀ hs b p {i h} → search hs b p ≡ just (found i h) → holdingAt hs i ≡ h
search-sound hs zero p ()
search-sound hs (suc b) p eq =
  pick-sound (holdingAt hs p) hs p (search hs b (suc p)) refl (search-sound hs b (suc p)) eq

search-bound : ∀ hs b p {i h} → search hs b p ≡ just (found i h) → (i < p + b) ≡ true
search-bound hs zero p ()
search-bound hs (suc b) p eq =
  pick-bound (holdingAt hs p) p (search hs b (suc p)) b (search-bound hs b (suc p)) eq

-- (1) A chain from a CA: each position on it has a cross-certificate, as it is
-- not the oldest CA, and its signer is next; the last one's signer is the
-- oldest CA, where the chain ends.
data Path (ss : Lineage) : Nat → List Nat → Set where
  oldest : Path ss (length ss) []
  link : ∀ {i ps} → (i < length ss) ≡ true → Path ss (signerOf ss i) ps → Path ss i (i ∷ ps)

private
  -- A path among the CAs after the first is one among all of them.
  later : ∀ s ss {i ps} → Path ss i ps → Path (s ∷ ss) (suc i) (map suc ps)
  later s ss oldest = oldest
  later s ss (link below rest) = link below (later s ss rest)

  fresh-from : ∀ {x y} g → x ≡ y → behind y g ≡ false → behind x g ≡ false
  fresh-from _ refl e = e

  only-oldest : ∀ {i} → (i < suc zero) ≡ true → i ≡ zero
  only-oldest {zero} _ = refl
  only-oldest {suc _} ()

  from-oldest : ∀ {i} → i ≡ zero → Path [] i []
  from-oldest refl = oldest

-- Every chain of a valid lineage, from a listed CA, is such a path.
chain-path : ∀ ss i → valid ss ≡ true → (i < suc (length ss)) ≡ true → Path ss i (chain ss i)
chain-path [] i _ b = from-oldest (only-oldest b)
chain-path (s ∷ ss) zero v _ = link refl (later s ss (chain-path ss s (right _ _ v) (left _ _ v)))
chain-path (s ∷ ss) (suc i) v b = later s ss (chain-path ss i (right _ (valid ss) v) b)

-- A new current CA keeps the lineage valid.
extend-valid : ∀ ss i → valid ss ≡ true → (i < suc (length ss)) ≡ true → valid (extend ss i) ≡ true
extend-valid ss i v b rewrite b = v

-- The decision on a value that etcd stores, and that is not older than the
-- adopted one.
record Current (f : Facts) : Set where
  constructor current-value
  field
    generation : Nat
    lineage : Lineage
    is-stored : stored f ≡ present generation lineage
    -- Not older than the value that the instance adopted.
    not-behind : behind (adopted f) generation ≡ false

-- How the instance can open the current CA.
data Opens (f : Facts) : Set where
  by-passphrase : opensCurrent f ≡ true → Opens f
  by-holding : opensCurrent f ≡ false → holdingAt (holdings f) zero ≡ heldSame → Opens f

-- (3) Why an instance rotates from the CA at a position: its passphrase opens
-- none of the current CA's keys and differs from the one it holds that CA
-- under, or the current CA, which it can open, expires.
data Cause (f : Facts) : Nat → Set where
  newer : opensCurrent f ≡ false → holdingAt (holdings f) zero ≡ heldOther → Cause f zero
  expires : expiring f ≡ true → Opens f → Cause f zero
  newer-than-older : ∀ {i} → opensCurrent f ≡ false → holdingAt (holdings f) zero ≡ notHeld →
                     holdingAt (holdings f) i ≡ heldOther → Cause f i

record Rotation (f : Facts) (i : Nat) : Set where
  field
    value : Current f
    -- (5) The signer is listed.
    signer-listed : (i < suc (length (Current.lineage value))) ≡ true
    cause : Cause f i

record Waiting (f : Facts) (i : Nat) : Set where
  field
    value : Current f
    -- (5) The issuer is listed.
    issuer-listed : (i < suc (length (Current.lineage value))) ≡ true
    -- (4) The instance cannot open the current CA, and holds this one under
    -- the passphrase it has.
    locked : opensCurrent f ≡ false
    not-current : holdingAt (holdings f) zero ≡ notHeld
    held : holdingAt (holdings f) i ≡ heldSame

record Maintenance (f : Facts) (remove rekey : Bool) : Set where
  field
    value : Current f
    opens : Opens f
    -- (2) Older CAs go only once every reporting instance relies on the
    -- current one.
    removal : remove ≡ true → relied f ≡ true
    -- The current CA's key is sealed again only under the passphrase that
    -- the instance holds it under, and only when that opens none of its keys.
    rekeying : rekey ≡ true → (opensCurrent f ≡ false) × (holdingAt (holdings f) zero ≡ heldSame)

-- (6) An adopted value is proposed again only when etcd's is missing, corrupt
-- or older.
data Restoring (f : Facts) : Set where
  lost : stored f ≡ missing → Restoring f
  damaged : stored f ≡ corrupt → Restoring f
  older : ∀ {g ss a} → stored f ≡ present g ss → adopted f ≡ just a → (g < a) ≡ true → Restoring f

private
  module _ (f : Facts) where
    hs : List Holding
    hs = holdings f
    first : Holding
    first = holdingAt hs zero
    held-after : Lineage → Maybe Found
    held-after ss = search hs (length ss) (suc zero)

    -- Each go takes the arguments of row with their equations to f.
    row-rotate : ∀ ss {i} → row (opensCurrent f) (expiring f) (relied f && nonEmpty ss) first (held-after ss) ≡ rotate i →
                 ((i < suc (length ss)) ≡ true) × Cause f i
    row-rotate ss = go (opensCurrent f) refl (expiring f) refl first refl (held-after ss) refl
      where
        go : ∀ o → opensCurrent f ≡ o → ∀ e → expiring f ≡ e → ∀ h → first ≡ h → ∀ found' → held-after ss ≡ found' → ∀ {i} →
             row o e (relied f && nonEmpty ss) h found' ≡ rotate i → ((i < suc (length ss)) ≡ true) × Cause f i
        go true o true e _ _ _ _ refl = refl , expires e (by-passphrase o)
        go true _ false _ _ _ _ _ ()
        go false o true e heldSame h _ _ refl = refl , expires e (by-holding o h)
        go false _ false _ heldSame _ _ _ ()
        go false o _ _ heldOther h _ _ refl = refl , newer o h
        go false o _ _ notHeld h (just (found i heldOther)) s refl =
          search-bound hs (length ss) (suc zero) s , newer-than-older o h (search-sound hs (length ss) (suc zero) s)
        go false _ _ _ notHeld _ (just (found _ heldSame)) _ ()
        go false _ _ _ notHeld _ (just (found _ notHeld)) _ ()
        go false _ _ _ notHeld _ nothing _ ()

    row-wait : ∀ ss {i} → row (opensCurrent f) (expiring f) (relied f && nonEmpty ss) first (held-after ss) ≡ wait i →
               ((i < suc (length ss)) ≡ true) × (opensCurrent f ≡ false) × (first ≡ notHeld) × (holdingAt hs i ≡ heldSame)
    row-wait ss = go (opensCurrent f) refl (expiring f) first refl (held-after ss) refl
      where
        go : ∀ o → opensCurrent f ≡ o → ∀ e h → first ≡ h → ∀ found' → held-after ss ≡ found' → ∀ {i} →
             row o e (relied f && nonEmpty ss) h found' ≡ wait i →
             ((i < suc (length ss)) ≡ true) × (opensCurrent f ≡ false) × (first ≡ notHeld) × (holdingAt hs i ≡ heldSame)
        go true _ true _ _ _ _ ()
        go true _ false _ _ _ _ ()
        go false _ true heldSame _ _ _ ()
        go false _ false heldSame _ _ _ ()
        go false _ _ heldOther _ _ _ ()
        go false o _ notHeld h (just (found i heldSame)) s refl =
          search-bound hs (length ss) (suc zero) s , o , h , search-sound hs (length ss) (suc zero) s
        go false _ _ notHeld _ (just (found _ heldOther)) _ ()
        go false _ _ notHeld _ (just (found _ notHeld)) _ ()
        go false _ _ notHeld _ nothing _ ()

    row-maintain : ∀ ss {r k} → row (opensCurrent f) (expiring f) (relied f && nonEmpty ss) first (held-after ss) ≡ maintain r k →
                   Opens f × (r ≡ true → relied f ≡ true) × (k ≡ true → (opensCurrent f ≡ false) × (first ≡ heldSame))
    row-maintain ss = go (opensCurrent f) refl (expiring f) first refl (relied f && nonEmpty ss) (left (relied f) (nonEmpty ss)) (held-after ss)
      where
        go : ∀ o → opensCurrent f ≡ o → ∀ e h → first ≡ h → ∀ removable → (removable ≡ true → relied f ≡ true) → ∀ found' {r k} →
             row o e removable h found' ≡ maintain r k →
             Opens f × (r ≡ true → relied f ≡ true) × (k ≡ true → (opensCurrent f ≡ false) × (first ≡ heldSame))
        go true _ true _ _ _ _ _ ()
        go true o false _ _ _ evidence _ refl = by-passphrase o , evidence , (λ ())
        go false _ true heldSame _ _ _ _ ()
        go false o false heldSame h _ evidence _ refl = by-holding o h , evidence , (λ _ → o , h)
        go false _ _ heldOther _ _ _ _ ()
        go false _ _ notHeld _ _ _ (just (found _ heldOther)) ()
        go false _ _ notHeld _ _ _ (just (found _ heldSame)) ()
        go false _ _ notHeld _ _ _ (just (found _ notHeld)) ()
        go false _ _ notHeld _ _ _ nothing ()

  -- No row proposes the adopted value.
  row-never-adopted : ∀ o e r h found' → row o e r h found' ≡ proposeAdopted → ⊥
  row-never-adopted true true _ _ _ ()
  row-never-adopted true false _ _ _ ()
  row-never-adopted false true _ heldSame _ ()
  row-never-adopted false false _ heldSame _ ()
  row-never-adopted false _ _ heldOther _ ()
  row-never-adopted false _ _ notHeld (just (found _ heldOther)) ()
  row-never-adopted false _ _ notHeld (just (found _ heldSame)) ()
  row-never-adopted false _ _ notHeld (just (found _ notHeld)) ()
  row-never-adopted false _ _ notHeld nothing ()

rotation : ∀ f {i} → decide f ≡ rotate i → Rotation f i
rotation f = go (stored f) refl (adopted f) refl
  where
    go : ∀ s → stored f ≡ s → ∀ a → adopted f ≡ a → ∀ {i} → start f s a ≡ rotate i → Rotation f i
    go missing _ (just _) _ ()
    go missing _ nothing _ ()
    go corrupt _ (just _) _ ()
    go corrupt _ nothing _ ()
    go (present g ss) s a a' = within (behind a g) refl
      where
        within : ∀ b → behind a g ≡ b → ∀ {i} → current f ss b ≡ rotate i → Rotation f i
        within true _ ()
        within false fresh eq with row-rotate f ss eq
        ... | bound , cause = record {value = current-value g ss s (fresh-from g a' fresh); signer-listed = bound; cause = cause}

waiting : ∀ f {i} → decide f ≡ wait i → Waiting f i
waiting f = go (stored f) refl (adopted f) refl
  where
    go : ∀ s → stored f ≡ s → ∀ a → adopted f ≡ a → ∀ {i} → start f s a ≡ wait i → Waiting f i
    go missing _ (just _) _ ()
    go missing _ nothing _ ()
    go corrupt _ (just _) _ ()
    go corrupt _ nothing _ ()
    go (present g ss) s a a' = within (behind a g) refl
      where
        within : ∀ b → behind a g ≡ b → ∀ {i} → current f ss b ≡ wait i → Waiting f i
        within true _ ()
        within false fresh eq with row-wait f ss eq
        ... | bound , closed' , not-current , held =
          record {value = current-value g ss s (fresh-from g a' fresh); issuer-listed = bound; locked = closed'; not-current = not-current; held = held}

maintenance : ∀ f {r k} → decide f ≡ maintain r k → Maintenance f r k
maintenance f = go (stored f) refl (adopted f) refl
  where
    go : ∀ s → stored f ≡ s → ∀ a → adopted f ≡ a → ∀ {r k} → start f s a ≡ maintain r k → Maintenance f r k
    go missing _ (just _) _ ()
    go missing _ nothing _ ()
    go corrupt _ (just _) _ ()
    go corrupt _ nothing _ ()
    go (present g ss) s a a' = within (behind a g) refl
      where
        within : ∀ b → behind a g ≡ b → ∀ {r k} → current f ss b ≡ maintain r k → Maintenance f r k
        within true _ ()
        within false fresh eq with row-maintain f ss eq
        ... | opens , removal , rekeying =
          record {value = current-value g ss s (fresh-from g a' fresh); opens = opens; removal = removal; rekeying = rekeying}

restoring : ∀ f → decide f ≡ proposeAdopted → Restoring f
restoring f = go (stored f) refl (adopted f) refl
  where
    go : ∀ s → stored f ≡ s → ∀ a → adopted f ≡ a → start f s a ≡ proposeAdopted → Restoring f
    go missing s _ _ _ = lost s
    go corrupt s _ _ _ = damaged s
    go (present g ss) s a a' = within a a' (behind a g) refl
      where
        within : ∀ a → adopted f ≡ a → ∀ b → behind a g ≡ b → current f ss b ≡ proposeAdopted → Restoring f
        within nothing _ true () _
        within (just _) a' true later _ = older s a' later
        within _ _ false _ eq =
          absurd (row-never-adopted (opensCurrent f) (expiring f) (relied f && nonEmpty ss) (holdingAt (holdings f) zero)
                    (search (holdings f) (length ss) (suc zero)) eq)
          where
            absurd : ⊥ → Restoring f
            absurd ()

-- (4) A lagging instance, which holds no listed CA under another passphrase
-- and cannot open the current CA, never rotates.
lagging : ∀ f {i} → opensCurrent f ≡ false → holdingAt (holdings f) zero ≡ notHeld →
          (∀ j → holdingAt (holdings f) j ≡ heldOther → ⊥) → decide f ≡ rotate i → ⊥
lagging f closed' not-current same eq = from (Rotation.cause (rotation f eq))
  where
    clash : ∀ {b} → b ≡ true → b ≡ false → ⊥
    clash refl ()
    held-not : ∀ {x} → x ≡ heldSame → x ≡ notHeld → ⊥
    held-not refl ()
    from : ∀ {i} → Cause f i → ⊥
    from (newer _ h) = same zero h
    from (expires _ (by-passphrase o)) = clash o closed'
    from (expires _ (by-holding _ h)) = held-not h not-current
    from (newer-than-older _ _ h) = same _ h
