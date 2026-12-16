{-# OPTIONS --safe --erasure #-}
module Kernel where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.String using (String; primStringEquality)

-- Whether a missing object may be created: by the leader of the recorded
-- attempt, and again only if it is not permanent.
mayCreate : (owner lease recorded permanent : Bool) → Bool
mayCreate true true false _ = true
mayCreate true true true false = true
mayCreate true true true true = false
mayCreate true false _ _ = false
mayCreate false _ _ _ = false

@0 pinned : ∀ owner lease → mayCreate owner lease true true ≡ false
pinned false _ = refl
pinned true false = refl
pinned true true = refl

@0 follower : ∀ owner recorded permanent → mayCreate owner false recorded permanent ≡ false
follower false _ _ = refl
follower true _ _ = refl

@0 unclaimed : ∀ lease recorded permanent → mayCreate false lease recorded permanent ≡ false
unclaimed _ _ _ = refl

-- Whether bootstrap starts or keeps enforcing Pod isolation, from the
-- declared rollout, its own record of the cluster and the live phase.
enforce : (immediate fresh absent enforced : Bool) → Bool
enforce _ _ _ true = true
enforce true _ _ false = true
enforce false true true false = true
enforce false true false false = false
enforce false false _ false = false

@0 kept : ∀ immediate fresh absent → enforce immediate fresh absent true ≡ true
kept _ _ _ = refl

-- An existing cluster always prepares first, also without live parameters.
@0 staged : ∀ absent → enforce false false absent false ≡ false
staged _ = refl

@0 resumed : ∀ fresh → enforce false fresh false false ≡ false
resumed false = refl
resumed true = refl

-- Why an object may go once the declaration leaves it out. An inventory is
-- the administrator's complete list of a kind and names it itself.
data Class : Set where
  component authority inventory : Class

-- A kind as the API addresses it.
record Kind : Set where
  constructor kind
  field
    class : Class
    version name plural : String

-- Every kind that bootstrap withdraws without an inventory, in the order of
-- withdrawal: what has the API call a component, then what runs, then what
-- it used, then what grants or limits authority. Objects of other kinds can
-- hold data and stay.
kinds : List Kind
kinds =
  kind component "admissionregistration.k8s.io/v1" "ValidatingWebhookConfiguration" "validatingwebhookconfigurations"
  ∷ kind component "admissionregistration.k8s.io/v1" "MutatingWebhookConfiguration" "mutatingwebhookconfigurations"
  ∷ kind component "apiregistration.k8s.io/v1" "APIService" "apiservices"
  ∷ kind component "apps/v1" "Deployment" "deployments"
  ∷ kind component "apps/v1" "DaemonSet" "daemonsets"
  ∷ kind component "batch/v1" "CronJob" "cronjobs"
  ∷ kind component "batch/v1" "Job" "jobs"
  ∷ kind component "v1" "Pod" "pods"
  ∷ kind component "autoscaling/v2" "HorizontalPodAutoscaler" "horizontalpodautoscalers"
  ∷ kind component "policy/v1" "PodDisruptionBudget" "poddisruptionbudgets"
  ∷ kind component "networking.k8s.io/v1" "Ingress" "ingresses"
  ∷ kind component "networking.k8s.io/v1" "NetworkPolicy" "networkpolicies"
  ∷ kind component "v1" "Service" "services"
  ∷ kind component "v1" "ConfigMap" "configmaps"
  ∷ kind component "v1" "ServiceAccount" "serviceaccounts"
  ∷ kind component "scheduling.k8s.io/v1" "PriorityClass" "priorityclasses"
  ∷ kind authority "rbac.authorization.k8s.io/v1" "ClusterRole" "clusterroles"
  ∷ kind authority "rbac.authorization.k8s.io/v1" "ClusterRoleBinding" "clusterrolebindings"
  ∷ kind authority "rbac.authorization.k8s.io/v1" "Role" "roles"
  ∷ kind authority "rbac.authorization.k8s.io/v1" "RoleBinding" "rolebindings"
  ∷ kind authority "admissionregistration.k8s.io/v1" "ValidatingAdmissionPolicy" "validatingadmissionpolicies"
  ∷ kind authority "admissionregistration.k8s.io/v1" "ValidatingAdmissionPolicyBinding" "validatingadmissionpolicybindings"
  ∷ kind authority "admissionregistration.k8s.io/v1" "MutatingAdmissionPolicy" "mutatingadmissionpolicies"
  ∷ kind authority "admissionregistration.k8s.io/v1" "MutatingAdmissionPolicyBinding" "mutatingadmissionpolicybindings"
  ∷ []

-- What bootstrap knows about a live object that its declaration leaves out.
record Facts : Set where
  constructor facts
  field
    -- The UID matches the record. An interrupted creation can leave a
    -- pending entry or an earlier UID, but still puts the claim on the object.
    recorded : Bool
    -- The object carries bootstrap's claim.
    claimed : Bool
    -- The declaration still has it under another record, or it is going.
    declared terminating : Bool
    finalizers loadBalancer ephemeral : Bool
    -- A Job or CronJob with work in progress.
    running : Bool

data Verdict : Set where
  leave disputed : Verdict
  keepFinalizers keepLoadBalancer keepEphemeral : Verdict
  orphan delete : Verdict

private
  dispose : Class → Facts → Verdict
  dispose component f with Facts.finalizers f | Facts.loadBalancer f | Facts.ephemeral f | Facts.running f
  ... | true | _ | _ | _ = keepFinalizers
  ... | false | true | _ | _ = keepLoadBalancer
  ... | false | false | true | _ = keepEphemeral
  ... | false | false | false | true = orphan
  ... | false | false | false | false = delete
  dispose authority _ = delete
  dispose inventory _ = delete

withdraw : Class → Facts → Verdict
withdraw c f with Facts.declared f | Facts.terminating f | Facts.claimed f | Facts.recorded f
... | true | _ | _ | _ = leave
... | false | true | _ | _ = leave
... | false | false | true | _ = dispose c f
... | false | false | false | true = disputed
... | false | false | false | false = leave

private
  removes : Verdict → Bool
  removes orphan = true
  removes delete = true
  removes _ = false

  lists : List Kind → String → Bool
  lists [] _ = false
  lists (k ∷ ks) name with primStringEquality (Kind.name k) name
  ... | true = true
  ... | false = lists ks name

  -- No kind that holds secrets, or that holds or places persistent data, is
  -- listed in any version.
  @0 namespaces : lists kinds "Namespace" ≡ false
  namespaces = refl

  @0 definitions : lists kinds "CustomResourceDefinition" ≡ false
  definitions = refl

  @0 statefulSets : lists kinds "StatefulSet" ≡ false
  statefulSets = refl

  @0 claims : lists kinds "PersistentVolumeClaim" ≡ false
  claims = refl

  @0 volumes : lists kinds "PersistentVolume" ≡ false
  volumes = refl

  @0 storageClasses : lists kinds "StorageClass" ≡ false
  storageClasses = refl

  @0 secrets : lists kinds "Secret" ≡ false
  secrets = refl

  -- An object without bootstrap's claim is never deleted.
  @0 foreign′ : ∀ c r d t fi lb ep ru → removes (withdraw c (facts r false d t fi lb ep ru)) ≡ false
  foreign′ _ _ true _ _ _ _ _ = refl
  foreign′ _ _ false true _ _ _ _ = refl
  foreign′ _ true false false _ _ _ _ = refl
  foreign′ _ false false false _ _ _ _ = refl

  -- A withdrawn grant cannot survive just because a run stopped before
  -- saving its new UID.
  @0 interruptedGrant : ∀ fi lb ep ru → withdraw authority (facts false true false false fi lb ep ru) ≡ delete
  interruptedGrant _ _ _ _ = refl

  @0 still : ∀ c r m t fi lb ep ru → withdraw c (facts r m true t fi lb ep ru) ≡ leave
  still _ _ _ _ _ _ _ _ = refl

  -- A component that could take data along stays.
  data Holds : Bool → Bool → Bool → Set where
    byFinalizer : ∀ {lb ep} → Holds true lb ep
    byLoadBalancer : ∀ {fi ep} → Holds fi true ep
    byVolume : ∀ {fi lb} → Holds fi lb true

  @0 disposes : ∀ r m d t {fi lb ep} ru → Holds fi lb ep → removes (dispose component (facts r m d t fi lb ep ru)) ≡ false
  disposes _ _ _ _ _ byFinalizer = refl
  disposes _ _ _ _ {true} _ byLoadBalancer = refl
  disposes _ _ _ _ {false} _ byLoadBalancer = refl
  disposes _ _ _ _ {true} _ byVolume = refl
  disposes _ _ _ _ {false} {true} _ byVolume = refl
  disposes _ _ _ _ {false} {false} _ byVolume = refl

  @0 storage : ∀ r m d t {fi lb ep} ru → Holds fi lb ep → removes (withdraw component (facts r m d t fi lb ep ru)) ≡ false
  storage _ _ true _ _ _ = refl
  storage _ _ false true _ _ = refl
  storage r true false false ru h = disposes r true false false ru h
  storage true false false false _ _ = refl
  storage false false false false _ _ = refl

  cascades : Verdict → Bool
  cascades delete = true
  cascades _ = false

  -- A Job that has started keeps its Pods, so that its work finishes.
  @0 unfinished : ∀ r m d t fi lb ep → cascades (dispose component (facts r m d t fi lb ep true)) ≡ false
  unfinished _ _ _ _ true _ _ = refl
  unfinished _ _ _ _ false true _ = refl
  unfinished _ _ _ _ false false true = refl
  unfinished _ _ _ _ false false false = refl

  @0 working : ∀ r m d t fi lb ep → cascades (withdraw component (facts r m d t fi lb ep true)) ≡ false
  working _ _ true _ _ _ _ = refl
  working _ _ false true _ _ _ = refl
  working r true false false fi lb ep = unfinished r true false false fi lb ep
  working true false false false _ _ _ = refl
  working false false false false _ _ _ = refl
