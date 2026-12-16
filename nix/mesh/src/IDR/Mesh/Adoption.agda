{-# OPTIONS --safe --erasure #-}

-- What an attached instance can claim to trust while its processes read the
-- files at different times. Files are published one set after another. A
-- process keeps the certificates of the files that it last read, and a
-- confirmation says that each process read files of the current generation, or
-- has all current certificates from earlier ones.
module IDR.Mesh.Adoption where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import IDR.Mesh.Retention using (_∈_; here; there)

private
  infixr 6 _∧_ _∨_
  _∧_ _∨_ : Bool → Bool → Bool
  true  ∧ b = b
  false ∧ _ = false
  true  ∨ _ = true
  false ∨ b = b

-- The certificates in the current files, and those that every process has.
record State (A : Set) : Set where
  constructor state
  field
    current common : List A
open State public

module _ {A : Set} (same : A → A → Bool) where

  private
    has : A → List A → Bool
    has x []       = false
    has x (y ∷ ys) = same x y ∨ has x ys

    covers : List A → List A → Bool
    covers xs []       = true
    covers xs (y ∷ ys) = has y xs ∧ covers xs ys

    meet : List A → List A → List A
    meet []       ys = []
    meet (x ∷ xs) ys with has x ys
    ... | true  = x ∷ meet xs ys
    ... | false = meet xs ys

  publish : List A → State A → State A
  publish next s = state next (meet (common s) next)

  confirm : State A → State A
  confirm s = state (current s) (current s)

  -- Whether the next files stay in the current generation: they add nothing.
  continues : List A → State A → Bool
  continues next s = covers (current s) next

  -- Whether there is nothing to confirm.
  adopted : State A → Bool
  adopted s = covers (common s) (current s)

  data @0 Reachable : State A → Set where
    start     : Reachable (state [] [])
    published : ∀ {s} next → Reachable s → Reachable (publish next s)
    confirmed : ∀ {s} → Reachable s → Reachable (confirm s)

  -- A process that a confirmation may count.
  data @0 Reader : State A → List A → Set where
    has-all   : ∀ {s files} → Reachable s → (∀ {x} → x ∈ current s → x ∈ files) → Reader s files
    later     : ∀ {s files} next → continues next s ≡ true → Reader s files → Reader (publish next s) files
    confirmed : ∀ {s files} → Reader s files → Reader (confirm s) files

  -- Any process. A confirmation leaves only readers.
  data @0 Process : State A → List A → Set where
    reader : ∀ {s files} → Reader s files → Process s files
    older  : ∀ {s files} next → Process s files → Process (publish next s) files

  module _ (@0 sound : ∀ {x y} → same x y ≡ true → x ≡ y) where

    private
      @0 has-sound : ∀ x ys → has x ys ≡ true → x ∈ ys
      has-sound x (y ∷ ys) yes with same x y in equal
      ... | false = there (has-sound x ys yes)
      ... | true  with sound equal
      ...   | refl = here

      @0 covers-sound : ∀ xs ys {y} → covers xs ys ≡ true → y ∈ ys → y ∈ xs
      covers-sound xs (z ∷ ys) yes member with has z xs in found
      covers-sound xs (z ∷ ys) yes here           | true  = has-sound z xs found
      covers-sound xs (z ∷ ys) yes (there member) | true  = covers-sound xs ys yes member
      covers-sound xs (z ∷ ys) ()  member         | false

      @0 meet-left : ∀ xs ys {x} → x ∈ meet xs ys → x ∈ xs
      meet-left (z ∷ xs) ys member with has z ys
      meet-left (z ∷ xs) ys here           | true  = here
      meet-left (z ∷ xs) ys (there member) | true  = there (meet-left xs ys member)
      meet-left (z ∷ xs) ys member         | false = there (meet-left xs ys member)

      @0 meet-right : ∀ xs ys {x} → x ∈ meet xs ys → x ∈ ys
      meet-right (z ∷ xs) ys member with has z ys in found
      meet-right (z ∷ xs) ys here           | true  = has-sound z ys found
      meet-right (z ∷ xs) ys (there member) | true  = meet-right xs ys member
      meet-right (z ∷ xs) ys member         | false = meet-right xs ys member

      @0 common-current : ∀ {s x} → Reachable s → x ∈ common s → x ∈ current s
      common-current start ()
      common-current (published {s} next _) member = meet-right (common s) next member
      common-current (confirmed _) member = member

      @0 reader-current : ∀ {s files x} → Reader s files → x ∈ current s → x ∈ files
      reader-current (has-all _ all) member = all member
      reader-current (later {s} next adds-nothing r) member =
        reader-current r (covers-sound (current s) next adds-nothing member)
      reader-current (confirmed r) member = reader-current r member

      @0 reader-common : ∀ {s files x} → Reader s files → x ∈ common s → x ∈ files
      reader-common (has-all reachable all) member = all (common-current reachable member)
      reader-common (later {s} next _ r) member = reader-common r (meet-left (common s) next member)
      reader-common (confirmed r) member = reader-current r member

    -- The instance reports only what each of its processes trusts. The issuer
    -- thus keeps an older certificate for any process that lacks the newer.
    @0 report-holds : ∀ {s files x} → Process s files → x ∈ common s → x ∈ files
    report-holds (reader r) member = reader-common r member
    report-holds (older {s} next p) member = report-holds p (meet-left (common s) next member)

    -- Without anything to confirm, each process trusts all current certificates.
    @0 adopted-holds : ∀ {s files x} → adopted s ≡ true → Process s files → x ∈ current s → x ∈ files
    adopted-holds {s} settled p member = report-holds p (covers-sound (common s) (current s) settled member)
