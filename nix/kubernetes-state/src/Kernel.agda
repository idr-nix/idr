{-# OPTIONS --safe --erasure #-}
module Kernel where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.String using (String; primStringEquality)

-- Candidates for pruning. A protected candidate still needs a retirement.
prune : (exclusive absent independent ours : Bool) → Bool
prune true true true true = true
prune _ _ _ _ = false

@0 protected : ∀ exclusive absent independent → prune exclusive absent independent false ≡ false
protected false _ _ = refl
protected true false _ = refl
protected true true false = refl
protected true true true = refl

@0 children : ∀ exclusive absent safe → prune exclusive absent false safe ≡ false
children false _ _ = refl
children true false _ = refl
children true true _ = refl

@0 scoped : ∀ absent independent safe → prune false absent independent safe ≡ false
scoped _ _ _ = refl

@0 declared : ∀ exclusive independent ours → prune exclusive false independent ours ≡ false
declared false _ _ = refl
declared true _ _ = refl

-- Also checked after a conflicting update, before deleting a candidate.
removable : (finalizer loadBalancer ephemeral : Bool) → Bool
removable false false false = true
removable _ _ _ = false

@0 finalized : ∀ l e → removable true l e ≡ false
finalized _ _ = refl

@0 address : ∀ f e → removable f true e ≡ false
address false _ = refl
address true _ = refl

@0 storage : ∀ f l → removable f l true ≡ false
storage false false = refl
storage false true = refl
storage true _ = refl

-- A Job can only be created again if no attempt ever began, not even an init
-- container. Its first generation, still suspended, under the standard
-- controller shows that. An empty status or an absent Pod alone does not.
recreate : (firstGeneration suspended standard untouched noPods : Bool) → Bool
recreate true true true true true = true
recreate _ _ _ _ _ = false

@0 resumed : ∀ first standard untouched absent → recreate first false standard untouched absent ≡ false
resumed false _ _ _ = refl
resumed true _ _ _ = refl

@0 edited : ∀ suspended standard untouched absent → recreate false suspended standard untouched absent ≡ false
edited _ _ _ _ = refl

-- What a rollback may restore of an object with credentials. A run that finds
-- an unknown one ends before its first write.
-- kept: the cluster holds the values that the last successful run sealed.
-- written: a run here announced the values, or this exact object is already
-- applied with the publisher's fields intact.
-- recovered: files of this machine still hold the sealed values.
data Point : Set where
  standing former lost unknown : Point

point : (kept written recovered : Bool) → Point
point true _ _ = standing
point false true true = former
point false true false = lost
point false false _ = unknown

-- A run leaves an unfinished rollout in place only if this holds with
-- written = true, as the next run will find the object.
restores : Point → Bool
restores standing = true
restores former = true
restores _ = false

-- Whatever the files hold, a value of another writer stays unknown.
@0 anotherWriter : ∀ recovered → point false false recovered ≡ unknown
anotherWriter _ = refl

-- Only sealed values are restored.
@0 unsealed : ∀ written → restores (point false written false) ≡ false
unsealed true = refl
unsealed false = refl

-- A kind as the API addresses it.
record Kind : Set where
  constructor kind
  field
    version name plural : String

-- Every kind that the publisher withdraws without a retirement. Never
-- derive a group or a plural from a chart, a definition or a kind's name.
kinds : List Kind
kinds =
  kind "apps/v1" "Deployment" "deployments"
  ∷ kind "v1" "ConfigMap" "configmaps"
  ∷ kind "v1" "Secret" "secrets"
  ∷ kind "v1" "ServiceAccount" "serviceaccounts"
  ∷ kind "v1" "Service" "services"
  ∷ kind "v1" "Pod" "pods"
  ∷ kind "apps/v1" "DaemonSet" "daemonsets"
  ∷ kind "batch/v1" "Job" "jobs"
  ∷ kind "batch/v1" "CronJob" "cronjobs"
  ∷ kind "networking.k8s.io/v1" "Ingress" "ingresses"
  ∷ kind "networking.k8s.io/v1" "NetworkPolicy" "networkpolicies"
  ∷ kind "policy/v1" "PodDisruptionBudget" "poddisruptionbudgets"
  ∷ kind "autoscaling/v2" "HorizontalPodAutoscaler" "horizontalpodautoscalers"
  ∷ []

private
  lists : List Kind → String → Bool
  lists [] _ = false
  lists (k ∷ ks) name with primStringEquality (Kind.name k) name
  ... | true = true
  ... | false = lists ks name

  -- No kind that holds or places persistent data is listed in any version.
  @0 namespaces : lists kinds "Namespace" ≡ false
  namespaces = refl

  @0 definitions : lists kinds "CustomResourceDefinition" ≡ false
  definitions = refl

  @0 statefulSets : lists kinds "StatefulSet" ≡ false
  statefulSets = refl

  @0 replicaSets : lists kinds "ReplicaSet" ≡ false
  replicaSets = refl

  @0 claims : lists kinds "PersistentVolumeClaim" ≡ false
  claims = refl

  @0 volumes : lists kinds "PersistentVolume" ≡ false
  volumes = refl

  @0 storageClasses : lists kinds "StorageClass" ≡ false
  storageClasses = refl
