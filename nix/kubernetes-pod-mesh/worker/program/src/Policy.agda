{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.String using (String; primStringEquality)
open import Agda.Builtin.List using (List; []; _∷_)

-- Losing a right ends even an existing attachment. Versions may arrive
-- in either order during a deployment, so a mismatch only delays a new one.
record Evidence : Set where
  constructor seen
  field
    bound sameAccount marked live approved sameTemplate rawAllowed : Bool
    current offered implemented : Bool

data Denial : Set where
  revoke refuse : String → Denial

authorize : Evidence → Maybe Denial
authorize (seen false _ _ _ _ _ _ _ _ _) = just (revoke "No binding for the Pod's namespace and ServiceAccount")
authorize (seen _ false _ _ _ _ _ _ _ _) = just (revoke "The binding is for another account")
authorize (seen _ _ false _ _ _ _ _ _ _) = just (revoke "The Pod was admitted for another binding")
authorize (seen _ _ _ false _ _ _ _ _ _) = just (revoke "The binding is being deleted")
authorize (seen _ _ _ _ false _ _ _ _ _) = just (revoke "The binding is not approved")
authorize (seen _ _ _ _ _ false _ _ _ _) = just (revoke "The binding now names another template")
authorize (seen _ _ _ _ _ _ false _ _ _) = just (revoke "A container may send raw packets, which the binding does not allow")
authorize (seen _ _ _ _ _ _ _ false _ _) = just (refuse "The binding's current generation awaits approval")
authorize (seen _ _ _ _ _ _ _ _ false _) = just (refuse "The template is not on this worker")
authorize (seen _ _ _ _ _ _ _ _ _ false) = just (refuse "The worker has another generation of the template")
authorize _ = nothing

@0 grant-needs-all : ∀ e → authorize e ≡ nothing →
  e ≡ seen true true true true true true true true true true
grant-needs-all (seen false _ _ _ _ _ _ _ _ _) ()
grant-needs-all (seen true false _ _ _ _ _ _ _ _) ()
grant-needs-all (seen true true false _ _ _ _ _ _ _) ()
grant-needs-all (seen true true true false _ _ _ _ _ _) ()
grant-needs-all (seen true true true true false _ _ _ _ _) ()
grant-needs-all (seen true true true true true false _ _ _ _) ()
grant-needs-all (seen true true true true true true false _ _ _) ()
grant-needs-all (seen true true true true true true true false _ _) ()
grant-needs-all (seen true true true true true true true true false _) ()
grant-needs-all (seen true true true true true true true true true false) ()
grant-needs-all (seen true true true true true true true true true true) _ = refl

keeps : Maybe Denial → Bool
keeps (just (revoke _)) = false
keeps _ = true

@0 keeps-needs-rights : ∀ e → keeps (authorize e) ≡ true →
  e ≡ seen true true true true true true true
           (Evidence.current e) (Evidence.offered e) (Evidence.implemented e)
keeps-needs-rights (seen false _ _ _ _ _ _ _ _ _) ()
keeps-needs-rights (seen true false _ _ _ _ _ _ _ _) ()
keeps-needs-rights (seen true true false _ _ _ _ _ _ _) ()
keeps-needs-rights (seen true true true false _ _ _ _ _ _) ()
keeps-needs-rights (seen true true true true false _ _ _ _ _) ()
keeps-needs-rights (seen true true true true true false _ _ _ _) ()
keeps-needs-rights (seen true true true true true true false _ _ _) ()
keeps-needs-rights (seen true true true true true true true _ _ _) _ = refl

@0 deployment-keeps : ∀ c o i →
  keeps (authorize (seen true true true true true true true c o i)) ≡ true
deployment-keeps false _ _ = refl
deployment-keeps true false _ = refl
deployment-keeps true true false = refl
deployment-keeps true true true = refl

-- An attachment is withdrawn on proof alone: a complete observation that
-- does not grant it. A broken watch or a partial list changes nothing.
withdraw : (complete granted : Bool) → Bool
withdraw true false = true
withdraw _ _ = false

@0 uncertainty-keeps : ∀ granted → withdraw false granted ≡ false
uncertainty-keeps _ = refl

@0 grant-keeps : ∀ complete → withdraw complete true ≡ false
grant-keeps false = refl
grant-keeps true = refl

@0 revocation-withdraws : withdraw true false ≡ true
revocation-withdraws = refl

-- A sandbox that the runtime does not list may still be starting. The
-- runtime registers it only after CNI has finished.
orphaned : (complete listed starting : Bool) → Bool
orphaned true false false = true
orphaned _ _ _ = false

@0 partial-list-keeps : ∀ listed starting → orphaned false listed starting ≡ false
partial-list-keeps _ _ = refl

@0 listed-keeps : ∀ complete starting → orphaned complete true starting ≡ false
listed-keeps false _ = refl
listed-keeps true _ = refl

@0 starting-keeps : ∀ complete listed → orphaned complete listed true ≡ false
starting-keeps false _ = refl
starting-keeps true false = refl
starting-keeps true true = refl

-- One signal per container and credential generation, after its files
-- changed and within its turn. A retried check cannot lead back here.
signal : (projected permitted signalled : Bool) → Bool
signal true true false = true
signal _ _ _ = false

@0 signals-once : ∀ projected permitted → signal projected permitted true ≡ false
signals-once false _ = refl
signals-once true false = refl
signals-once true true = refl

@0 files-first : ∀ permitted signalled → signal false permitted signalled ≡ false
files-first _ _ = refl

@0 needs-turn : ∀ projected signalled → signal projected false signalled ≡ false
needs-turn false _ = refl
needs-turn true _ = refl

-- A check proves something only about the container and the generation that
-- it ran against.
accept : (sameContainer sameGeneration passed : Bool) → Bool
accept true true true = true
accept _ _ _ = false

@0 replaced-container : ∀ generation passed → accept false generation passed ≡ false
replaced-container _ _ = refl

@0 superseded-generation : ∀ container passed → accept container false passed ≡ false
superseded-generation false _ = refl
superseded-generation true _ = refl

@0 failed-check : ∀ container generation → accept container generation false ≡ false
failed-check false _ = refl
failed-check true false = refl
failed-check true true = refl

-- For each credential the requested and approved containers can change
-- independently. A removed name must disappear even during a rollout.
named : String → List String → Bool
named _ [] = false
named x (y ∷ ys) with primStringEquality x y
... | true = true
... | false = named x ys

recipients : List String → List String → List String
recipients [] _ = []
recipients (x ∷ xs) approved with named x approved
... | true = x ∷ recipients xs approved
... | false = recipients xs approved

data @0 Member (x : String) : List String → Set where
  first : ∀ {xs} → Member x (x ∷ xs)
  next : ∀ {y xs} → Member x xs → Member x (y ∷ xs)

record @0 Authorized (x : String) (requested approved : List String) : Set where
  constructor both
  field
    asked : Member x requested
    granted : named x approved ≡ true

@0 skip : ∀ {x y xs ys} → Authorized x xs ys → Authorized x (y ∷ xs) ys
skip (both r a) = both (next r) a

@0 only-granted : ∀ xs ys {x} → Member x (recipients xs ys) → Authorized x xs ys
only-granted [] _ ()
only-granted (y ∷ xs) ys p with named y ys in eq
... | false = skip (only-granted xs ys p)
... | true with p
...   | first = both first eq
...   | next rest = skip (only-granted xs ys rest)
