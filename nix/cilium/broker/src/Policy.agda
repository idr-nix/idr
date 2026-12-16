{-# OPTIONS --erasure #-}

-- What the broker does with a request, given its record of the sandbox's
-- interface. The caller may be a compromised worker, or a runtime that lost
-- the answer to its previous request.
module Policy where

{-# FOREIGN GHC import qualified Decision #-}

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.String using (String; primStringEquality)

-- The registration was read after the snapshot of attachments.
orphan : (registered : Maybe String) (recorded : String) → Bool
orphan nothing _ = false
orphan (just current) recorded with primStringEquality current recorded
... | true = false
... | false = true
{-# COMPILE GHC orphan as orphan #-}

private
  @0 unregistered : ∀ g → orphan nothing g ≡ false
  unregistered _ = refl

  @0 superseded : ∀ c g → orphan (just c) g ≡ true → primStringEquality c g ≡ false
  superseded c g p with primStringEquality c g
  superseded c g () | true
  ... | false = refl

data Command : Set where
  add check delete : Command
{-# COMPILE GHC Command = data Decision.Command (Decision.Add | Decision.Check | Decision.Delete) #-}

-- An attachment is pending from before the plugin starts until it succeeds.
data Record : Set where
  none pending attached : Record
{-# COMPILE GHC Record = data Decision.Record (Decision.None | Decision.Pending | Decision.Attached) #-}

-- The descriptor that came with the request: none, the namespace recorded
-- for this attachment, one without any attachment, or another attachment's.
data Namespace : Set where
  missing recorded free claimed : Namespace
{-# COMPILE GHC Namespace = data Decision.Namespace (Decision.Missing | Decision.Recorded | Decision.Free | Decision.Claimed) #-}

data Decision : Set where
  create repair reuse verify remove refuse : Decision
{-# COMPILE GHC Decision = data Decision.Decision (Decision.Create | Decision.Repair | Decision.Reuse | Decision.Verify | Decision.Remove | Decision.Refuse) #-}

decide : Command → Record → Namespace → (samePod : Bool) → Decision
decide add none free _ = create
decide add pending recorded true = repair
decide add attached recorded true = reuse
decide check attached recorded true = verify
decide delete none missing _ = remove
decide delete none free _ = remove
decide delete pending missing true = remove
decide delete pending recorded true = remove
decide delete attached missing true = remove
decide delete attached recorded true = remove
decide _ _ _ _ = refuse
{-# COMPILE GHC decide as decide #-}

private
  data Held : Record → Set where
    pending : Held pending
    attached : Held attached

  -- No request reaches into the namespace of another attachment.
  exclusive : ∀ c r p → decide c r claimed p ≡ refuse
  exclusive add none _ = refl
  exclusive add pending _ = refl
  exclusive add attached _ = refl
  exclusive check none _ = refl
  exclusive check pending _ = refl
  exclusive check attached _ = refl
  exclusive delete none _ = refl
  exclusive delete pending _ = refl
  exclusive delete attached _ = refl

  -- Nor does a held attachment follow its sandbox to another namespace.
  fixed : ∀ c {r} p → Held r → decide c r free p ≡ refuse
  fixed add _ pending = refl
  fixed add _ attached = refl
  fixed check _ pending = refl
  fixed check _ attached = refl
  fixed delete _ pending = refl
  fixed delete _ attached = refl

  -- Another Pod can neither use nor remove it.
  owned : ∀ c {r} n → Held r → decide c r n false ≡ refuse
  owned add missing pending = refl
  owned add recorded pending = refl
  owned add free pending = refl
  owned add claimed pending = refl
  owned add missing attached = refl
  owned add recorded attached = refl
  owned add free attached = refl
  owned add claimed attached = refl
  owned check missing pending = refl
  owned check recorded pending = refl
  owned check free pending = refl
  owned check claimed pending = refl
  owned check missing attached = refl
  owned check recorded attached = refl
  owned check free attached = refl
  owned check claimed attached = refl
  owned delete missing pending = refl
  owned delete recorded pending = refl
  owned delete free pending = refl
  owned delete claimed pending = refl
  owned delete missing attached = refl
  owned delete recorded attached = refl
  owned delete free attached = refl
  owned delete claimed attached = refl

  -- A sandbox whose namespace is gone can always be removed.
  removable : ∀ r → decide delete r missing true ≡ remove
  removable none = refl
  removable pending = refl
  removable attached = refl

  -- Only a namespace without an attachment gets a new one.
  fresh : ∀ c r n p → decide c r n p ≡ create → n ≡ free
  fresh _ _ free _ _ = refl
  fresh add none missing _ ()
  fresh add none recorded _ ()
  fresh add none claimed _ ()
  fresh add pending missing _ ()
  fresh add pending recorded true ()
  fresh add pending recorded false ()
  fresh add pending claimed _ ()
  fresh add attached missing _ ()
  fresh add attached recorded true ()
  fresh add attached recorded false ()
  fresh add attached claimed _ ()
  fresh check none missing _ ()
  fresh check none recorded _ ()
  fresh check none claimed _ ()
  fresh check pending missing _ ()
  fresh check pending recorded _ ()
  fresh check pending claimed _ ()
  fresh check attached missing _ ()
  fresh check attached recorded true ()
  fresh check attached recorded false ()
  fresh check attached claimed _ ()
  fresh delete none missing _ ()
  fresh delete none recorded _ ()
  fresh delete none claimed _ ()
  fresh delete pending missing true ()
  fresh delete pending missing false ()
  fresh delete pending recorded true ()
  fresh delete pending recorded false ()
  fresh delete pending claimed _ ()
  fresh delete attached missing true ()
  fresh delete attached missing false ()
  fresh delete attached recorded true ()
  fresh delete attached recorded false ()
  fresh delete attached claimed _ ()
