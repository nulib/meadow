defmodule Meadow.Data.Types.ControlledTermTest do
  @moduledoc false
  use Meadow.AuthorityCase
  use Meadow.DataCase

  alias Meadow.Data.Types.ControlledTerm

  @controlled_term %{
    id: "http://id.loc.gov/authorities/names/nb2015010626",
    label: "Border Collie Trust Great Britain",
    variants: [
      "Border Collie Trust G.B.",
      "Border Collie Trust GB",
      "BCT G.B. (Border Collie Trust G.B.)",
      "BCT GB (Border Collie Trust G.B.)",
      "BCTGB (Border Collie Trust G.B.)"
    ]
  }

  describe "Meadow.Data.Types.ControlledTerm" do
    test "cast/1" do
      assert {:ok, @controlled_term} == ControlledTerm.cast(@controlled_term)
      assert {:ok, @controlled_term} == ControlledTerm.cast(@controlled_term.id)
      assert ControlledTerm.cast(1234) == {:error, [message: "Invalid controlled term type"]}

      assert {:error, [message: :unknown_authority]} ==
               ControlledTerm.cast("totallywrong")
    end

    test "dump/1" do
      assert ControlledTerm.dump(@controlled_term) == {:ok, @controlled_term.id}
      assert ControlledTerm.dump(134_524) == :error
    end

    test "load/1" do
      assert ControlledTerm.load(@controlled_term.id) == {:ok, @controlled_term}

      assert ControlledTerm.load("bad-id") == {:ok, %{id: "bad-id", label: "", variants: []}}
    end
  end

  describe "normalize term IDs" do
    setup do
      expected = %{
        id: "https://sws.geonames.org/5347269/",
        label: "Faculty Glade",
        variants: []
      }

      with authoritex_config <- Application.get_all_env(:authoritex) do
        Application.put_env(:authoritex, :authorities, [Authoritex.GeoNames])
        Meadow.Data.ControlledTerms.cache!(expected)

        on_exit(fn ->
          Application.put_all_env([{:authoritex, authoritex_config}])
        end)
      end

      {:ok, %{expected: expected}}
    end

    test "cast/1", %{expected: expected} do
      assert ControlledTerm.cast("https://sws.geonames.org/5347269/") == {:ok, expected}
      assert ControlledTerm.cast("http://sws.geonames.org/5347269/") == {:ok, expected}
      assert ControlledTerm.cast("https://sws.geonames.org/5347269") == {:ok, expected}
      assert ControlledTerm.cast("http://sws.geonames.org/5347269") == {:ok, expected}
    end

    test "dump/1", %{expected: expected} do
      assert ControlledTerm.dump("https://sws.geonames.org/5347269/") == {:ok, expected.id}
      assert ControlledTerm.dump("http://sws.geonames.org/5347269/") == {:ok, expected.id}
      assert ControlledTerm.dump("https://sws.geonames.org/5347269") == {:ok, expected.id}
      assert ControlledTerm.dump("http://sws.geonames.org/5347269") == {:ok, expected.id}
    end

    test "dump/1 normalizes IDs in maps", %{expected: expected} do
      alternate = "http://sws.geonames.org/5347269"
      assert ControlledTerm.dump(%{id: alternate}) == {:ok, expected.id}
      assert ControlledTerm.dump(%{"id" => alternate}) == {:ok, expected.id}
    end

    test "load/1", %{expected: expected} do
      assert ControlledTerm.load("https://sws.geonames.org/5347269/") == {:ok, expected}
      assert ControlledTerm.load("http://sws.geonames.org/5347269/") == {:ok, expected}
      assert ControlledTerm.load("https://sws.geonames.org/5347269") == {:ok, expected}
      assert ControlledTerm.load("http://sws.geonames.org/5347269") == {:ok, expected}
    end
  end
end
