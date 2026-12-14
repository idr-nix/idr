{authelia}: let
  web = authelia.web.overrideAttrs {
    patches = [./password-form.patch];
  };
in
  (authelia.override {authelia-web = web;}).overrideAttrs {
    patches = [./password-change.patch];
  }
