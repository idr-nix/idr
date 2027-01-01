top: {
  config,
  lib,
  ...
}: {
  options.idr.meta.roles = lib.mkOption {
    description = ''
      What each role of the project declares about itself, by role name: its
      ID and whatever else other roles need, such as the mesh IDs of its
      services. The flake has it as `idr.meta.roles`, so that roles of this
      project and of others read it without evaluating a machine.
    '';
    default = {};
    example = lib.literalExpression ''
      {
        web = {
          id = "0a1b2c3d4e5f";
          nginxId = "5f4e3d2c1b0a";
        };
      }
    '';
    type = lib.types.attrsOf (lib.types.submodule ({
      name,
      config,
      ...
    }: {
      freeformType = lib.types.attrsOf lib.types.anything;
      options = {
        id = lib.mkOption {
          type = lib.types.strMatching "[0-9a-f]{12}";
          example = "0a1b2c3d4e5f";
          description = ''
            ID of the role, twelve lowercase hexadecimal digits. It keeps the
            role's names apart from those of a role with the same name in
            another project.
          '';
        };
        name = lib.mkOption {
          type = lib.types.str;
          readOnly = true;
          default = "${name}-${config.id}";
          defaultText = lib.literalExpression ''"<role>-''${id}"'';
          description = ''
            The role's name with its ID. The role's options are
            `idr.roles.<name>`, and the members of the group `role-<name>`
            read its secrets.
          '';
        };
      };
    }));
  };

  config.flake.idr.meta = config.idr.meta;
}
