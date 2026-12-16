{-# OPTIONS --erasure #-}

-- Compile the finite rules into Go tables. Missing entries always deny.
module Generate where

open import Agda.Builtin.Bool
open import Agda.Builtin.IO
open import Agda.Builtin.Maybe
open import Agda.Builtin.String
open import Agda.Builtin.Unit
open import Enrollment

infixr 5 _++_
_++_ : String → String → String
_++_ = primStringAppend

bool : Bool → String
bool true = "true"
bool false = "false"

both : (Bool → String) → String
both f = f false ++ f true

step : Bool → Bool → Bool → String
step found name address with member found name address
... | nothing = ""
... | just next =
  "{found:" ++ bool found ++ ", name:" ++ bool name ++ ", address:" ++ bool address ++ "}: " ++ bool next ++ ",\n"

grant : Bool → Bool → Bool → Bool → Bool → Bool → String
grant fresh sameKey bound closed retiring revoked' with reserve fresh sameKey bound closed retiring revoked'
... | false = ""
... | true =
  "{fresh:" ++ bool fresh ++ ", sameKey:" ++ bool sameKey ++ ", bound:" ++ bool bound ++
  ", closed:" ++ bool closed ++ ", retiring:" ++ bool retiring ++ ", revoked:" ++ bool revoked' ++ "}: true,\n"

release : Bool → Bool → Bool → Bool → Bool → Bool → String
release r p s e m h with retire r p s e m h
... | false = ""
... | true =
  "{revoked:" ++ bool r ++ ", present:" ++ bool p ++ ", stable:" ++ bool s ++
  ", expired:" ++ bool e ++ ", marked:" ++ bool m ++ ", hour:" ++ bool h ++ "}: true,\n"

postulate emit : String → IO ⊤
{-# FOREIGN GHC import qualified Data.Text.IO #-}
{-# COMPILE GHC emit = Data.Text.IO.putStrLn #-}

main : IO ⊤
main = emit (
  "package main\n\nvar memberStep = map[peerMatch]bool{\n" ++
  (both λ f → both λ n → both (step f n)) ++ "}\n\nvar mayReserve = map[reservation]bool{\n" ++
  (both λ f → both λ k → both λ b → both λ c → both λ t → both (grant f k b c t)) ++ "}\n\nvar mayRetire = map[retirement]bool{\n" ++
  (both λ r → both λ p → both λ s → both λ e → both λ m → both (release r p s e m)) ++ "}")
