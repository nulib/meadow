defmodule Meadow.Data.Works.MetadataWriterTest do
  use Meadow.AuthorityCase
  use Meadow.DataCase

  alias Meadow.Data.Schemas.ControlledMetadataEntry
  alias Meadow.Data.Works.MetadataWriter

  test "controlled updates deduplicate and remove GeoNames aliases by canonical ID" do
    work = work_fixture(%{descriptive_metadata: %{title: "Test"}})
    authorities = Application.fetch_env!(:authoritex, :authorities)
    on_exit(fn -> Application.put_env(:authoritex, :authorities, authorities) end)
    Application.put_env(:authoritex, :authorities, [Authoritex.GeoNames])

    canonical = "https://sws.geonames.org/5347269/"
    Meadow.Data.ControlledTerms.cache!(%{id: canonical, label: "Faculty Glade", variants: []})
    alternate = %{term: "http://sws.geonames.org/5347269"}

    ids =
      from(e in ControlledMetadataEntry,
        where: e.work_id == ^work.id and e.field == "location",
        select: type(e.term, :string)
      )

    MetadataWriter.replace_controlled_values([work.id], :location, [], [
      alternate,
      %{term: canonical}
    ])

    assert Repo.all(ids) == [canonical]

    MetadataWriter.replace_controlled_values([work.id], :location, [], [alternate])
    assert Repo.all(ids) == [canonical]

    MetadataWriter.replace_controlled_values([work.id], :location, [alternate], [])
    assert Repo.all(ids) == []
  end
end
