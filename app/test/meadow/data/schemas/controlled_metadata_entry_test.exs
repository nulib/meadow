defmodule Meadow.Data.Schemas.ControlledMetadataEntryTest do
  @moduledoc false
  use Meadow.AuthorityCase
  use Meadow.DataCase

  alias Meadow.Data.Schemas.ControlledMetadataEntry

  @valid_attrs %{
    object_id: Ecto.UUID.generate(),
    field: "contributor",
    role: %{id: "aut", scheme: "marc_relator"},
    term: %{id: "mock1:result1"}
  }

  @invalid_attrs %{
    object_id: Ecto.UUID.generate(),
    field: "contributor",
    role: %{id: "aut", scheme: "marc_relator"},
    term: %{id: "wrong"}
  }

  @valid_subject_attributes %{
    object_id: Ecto.UUID.generate(),
    field: "subject",
    role: %{id: "TOPICAL", scheme: "subject_role"},
    term: %{id: "mock1:result1"}
  }

  @invalid_subject_attributes %{
    object_id: Ecto.UUID.generate(),
    field: "subject",
    term: %{id: "mock1:result1"}
  }

  describe "changeset" do
    test "with valid attributes is successful" do
      changeset = %ControlledMetadataEntry{} |> ControlledMetadataEntry.changeset(@valid_attrs)
      assert changeset.valid?
    end

    test "with invalid attributes is not successful" do
      changeset = %ControlledMetadataEntry{} |> ControlledMetadataEntry.changeset(@invalid_attrs)
      refute changeset.valid?
    end
  end

  describe "changeset_with_role" do
    test "with valid attributes is successful" do
      changeset =
        %ControlledMetadataEntry{}
        |> ControlledMetadataEntry.changeset_with_role(@valid_subject_attributes)

      assert changeset.valid?
    end

    test "with invalid attributes is not successful" do
      changeset =
        %ControlledMetadataEntry{}
        |> ControlledMetadataEntry.changeset_with_role(@invalid_subject_attributes)

      refute changeset.valid?
    end
  end

  describe "from_string/1" do
    setup do
      with authoritex_config <- Application.get_all_env(:authoritex) do
        Application.put_env(:authoritex, :authorities, [
          Authoritex.LOC.SubjectHeadings,
          Authoritex.LOC.Names,
          Authoritex.FAST.Personal,
          Authoritex.FAST.Geographic
        ])
         Meadow.Data.ControlledTerms.cache!(%{
           id: "http://id.loc.gov/authorities/subjects/sh2002006395",
           label: "Library",
           variants: []
         })
         Meadow.Data.ControlledTerms.cache!(%{
           id: "http://id.loc.gov/authorities/names/n79091588",
           label: "Dewey, Melvil, 1851-1931",
           variants: []
         })
         Meadow.Data.ControlledTerms.cache!(%{
           id: "http://id.worldcat.org/fast/1204903",
           label: "Illinois--Evanston",
           variants: []
         })
         Meadow.Data.ControlledTerms.cache!(%{
           id: "http://id.worldcat.org/fast/41002",
           label: "Dewey, Melvil, 1851-1931",
           variants: []
         })
        on_exit(fn ->
          Application.put_all_env([{:authoritex, authoritex_config}])
        end)
      end
      :ok
    end

    test "qualified subject" do
      assert "GEOGRAPHICAL:http://id.loc.gov/authorities/subjects/sh2002006395"
             |> ControlledMetadataEntry.from_string() == %{
               role: %{id: "GEOGRAPHICAL", scheme: "subject_role"},
               term: %{id: "http://id.loc.gov/authorities/subjects/sh2002006395"}
             }
    end

    test "unqualified subject" do
      assert "http://id.loc.gov/authorities/subjects/sh2002006395"
             |> ControlledMetadataEntry.from_string() == %{
               term: %{id: "http://id.loc.gov/authorities/subjects/sh2002006395"}
             }
    end

    test "marc relator" do
      assert "pbl:http://id.loc.gov/authorities/names/n79091588"
             |> ControlledMetadataEntry.from_string() == %{
               role: %{id: "pbl", scheme: "marc_relator"},
               term: %{id: "http://id.loc.gov/authorities/names/n79091588"}
             }
    end

    test "non-URI subject" do
      assert "GEOGRAPHICAL:fst01204903"
             |> ControlledMetadataEntry.from_string() == %{
               role: %{id: "GEOGRAPHICAL", scheme: "subject_role"},
               term: %{id: "http://id.worldcat.org/fast/1204903"}
             }
    end

    test "non-URI unqualified subject" do
      assert "fst1204903"
             |> ControlledMetadataEntry.from_string() == %{
               term: %{id: "http://id.worldcat.org/fast/1204903"}
             }
    end

    test "non-URI marc relator" do
      assert "pbl:fst0041002"
             |> ControlledMetadataEntry.from_string() == %{
               role: %{id: "pbl", scheme: "marc_relator"},
               term: %{id: "http://id.worldcat.org/fast/41002"}
             }
    end
  end
end
