defmodule Meadow.Ingest.ProvenanceTest do
  use ExUnit.Case, async: true

  alias Meadow.Ingest.Provenance

  @premis "edu.northwestern.library.premis"
  @rights "edu.northwestern.library.rights"
  @image_quality "edu.northwestern.library.imageQuality"
  @print "http://cv.iptc.org/newscodes/digitalsourcetype/print"

  setup_all do
    {:ok, provenance} = "test/fixtures/provenance.json" |> File.read!() |> Provenance.parse()
    {:ok, provenance: provenance}
  end

  describe "parse/1" do
    test "rejects a file that isn't JSON" do
      assert Provenance.parse("WEBVTT") == {:error, "is not valid JSON"}
    end

    test "rejects a file that describes no files" do
      assert Provenance.parse(~s({"work": {}})) == {:error, "does not describe any files"}
      assert Provenance.parse(~s({"files": []})) == {:error, "does not describe any files"}
      assert Provenance.parse(~s([1, 2])) == {:error, "does not describe any files"}
    end
  end

  describe "accession_numbers/1" do
    test "includes each file's accession number and id", %{provenance: provenance} do
      assert Provenance.accession_numbers(provenance) ==
               MapSet.new(~w(Hinton_001_p Hinton_001_a file-access Hinton_001_d))
    end
  end

  describe "manifest/3" do
    test "is an error for a file the provenance file doesn't describe", %{provenance: provenance} do
      assert Provenance.manifest(provenance, "Hinton_002_a") == {:error, :not_found}
    end

    test "takes the digital source type from the file", %{provenance: provenance} do
      assert {:ok, %{digital_source_type: @print}} =
               Provenance.manifest(provenance, "Hinton_001_a")
    end

    test "falls back to digital capture", %{provenance: provenance} do
      assert {:ok, %{digital_source_type: type, actions: [created | _]}} =
               provenance |> Map.delete("c2pa") |> Provenance.manifest("Hinton_001_a")

      assert type == "http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture"
      assert created["digitalSourceType"] == type
    end

    test "opens with the event that produced the file", %{provenance: provenance} do
      {:ok, %{actions: [created | _]}} = Provenance.manifest(provenance, "Hinton_001_a")

      assert created["action"] == "c2pa.created"
      assert created["when"] == "2026-06-10T23:16:03-05:00"
      assert created["digitalSourceType"] == @print
      assert created["description"] == "One camera capture, exported as two TIFFs."
      assert created["softwareAgent"] == %{"name" => "Capture One Macintosh"}

      assert created["parameters"][@premis] == %{
               "eventType" => "capture",
               "eventTypeUri" => "http://id.loc.gov/vocabulary/preservation/eventType/cap",
               "outcome" => "success",
               "agents" => [
                 %{
                   "name" => "Phase One iXH 150MP",
                   "type" => "hardware",
                   "role" => "executing hardware",
                   "version" => "iXH 150MP, v1.05.1 (FWR)"
                 },
                 %{
                   "name" => "Capture One Macintosh",
                   "type" => "software",
                   "role" => "executing program"
                 }
               ]
             }
    end

    test "carries the work's rights, without empty values or the digital creator",
         %{provenance: provenance} do
      {:ok, %{actions: [created | _]}} = Provenance.manifest(provenance, "Hinton_001_a")

      assert created["parameters"][@rights] == %{
               "statementUri" => "http://rightsstatements.org/vocab/InC-EDU/1.0/",
               "copyrightNotice" =>
                 "For rights and usage information please contact Example University Libraries"
             }
    end

    test "follows with the file's other events in date order", %{provenance: provenance} do
      {:ok, %{actions: actions}} = Provenance.manifest(provenance, "Hinton_001_a")

      assert Enum.map(actions, &{&1["action"], &1["when"]}) == [
               {"c2pa.created", "2026-06-10T23:16:03-05:00"},
               {"#{@premis}.validation", "2025-12-04T11:48:35-06:00"},
               {"c2pa.edited.metadata", "2026-06-17T15:17:33-05:00"}
             ]

      metadata = List.last(actions)
      assert metadata["softwareAgent"] == %{"name" => "Adobe Bridge", "version" => "2024"}
      assert metadata["description"] == "Embedded IPTC/XMP metadata saved."
    end

    test "leaves out events the file was only the source of", %{provenance: provenance} do
      {:ok, %{actions: actions}} = Provenance.manifest(provenance, "Hinton_001_a")
      refute Enum.any?(actions, &(&1["description"] == "TIFF converted to JPEG."))

      {:ok, %{actions: [created | _]}} = Provenance.manifest(provenance, "Hinton_001_d")
      assert created["action"] == "c2pa.created"
      assert created["description"] == "TIFF converted to JPEG."
      assert created["softwareAgent"] == %{"name" => "libvips", "version" => "8.16"}
    end

    test "puts events with no usable date last, and leaves the date out",
         %{provenance: provenance} do
      {:ok, %{actions: actions}} = Provenance.manifest(provenance, "Hinton_001_p")

      assert Enum.map(actions, & &1["action"]) == [
               "c2pa.created",
               "c2pa.edited.metadata",
               "#{@premis}.qualityReview"
             ]

      review = List.last(actions)
      refute Map.has_key?(review, "when")

      assert review["parameters"][@premis] == %{
               "eventType" => "quality review",
               "outcome" => "success"
             }
    end

    test "reports an image quality result on the validation that produced it",
         %{provenance: provenance} do
      {:ok, %{actions: actions}} = Provenance.manifest(provenance, "Hinton_001_a")
      validation = Enum.find(actions, &(&1["action"] == "#{@premis}.validation"))

      assert validation["parameters"][@premis]["outcome"] == "fail"

      assert validation["parameters"][@premis]["outcomeDetail"] ==
               "Overall FAIL (Geometric Distortion)."

      assert validation["parameters"][@image_quality] == [
               %{
                 "overallRating" => "FAIL",
                 "scope" => "session",
                 "targetType" => "FADGI 19264",
                 "dateAnalyzed" => "2025-12-04T11:48:35-06:00",
                 "software" => %{"name" => "Golden Thread", "version" => "2.1"},
                 "standard" => %{
                   "name" => "FADGI",
                   "profileName" => "Documents (Unbound), General Collections"
                 }
               }
             ]
    end

    test "reports an image quality result with no validation event as one",
         %{provenance: provenance} do
      {:ok, %{actions: [_created, validation]}} = Provenance.manifest(provenance, "Hinton_001_d")

      assert validation["action"] == "#{@premis}.validation"
      assert validation["when"] == "2026-06-18T10:00:00-05:00"
      assert validation["softwareAgent"] == %{"name" => "Golden Thread", "version" => "2.1"}
      assert validation["parameters"][@premis]["outcome"] == "3 star"

      assert [%{"overallRating" => "3 star", "scope" => "object"}] =
               validation["parameters"][@image_quality]
    end

    test "never names a person or repeats a serial number, note or embedded metadata",
         %{provenance: provenance} do
      for accession_number <- ~w(Hinton_001_p Hinton_001_a Hinton_001_d) do
        {:ok, manifest} = Provenance.manifest(provenance, accession_number)
        json = Jason.encode!(manifest)

        refute json =~ ~s("cb")
        refute json =~ "implementer"
        refute json =~ "EXAMPLE-0001"
        refute json =~ "EXAMPLE-0002"
        refute json =~ "Staff initials"
        refute json =~ "Z:/"
      end
    end

    test "adds the repository's events to the history", %{provenance: provenance} do
      events = [
        %{
          type: "replication",
          uri: "http://id.loc.gov/vocabulary/preservation/eventType/rep",
          when: "2026-12-14T16:00:02Z",
          detail: "Copied to preservation storage",
          outcome: "success",
          agents: [meadow()]
        },
        %{
          type: "message digest calculation",
          when: "2026-12-14T16:00:01Z",
          outcome: "success",
          agents: [meadow()],
          extra: %{"fixity" => %{"messageDigestAlgorithm" => "SHA-256", "messageDigest" => "abc"}}
        }
      ]

      {:ok, %{actions: actions}} = Provenance.manifest(provenance, "Hinton_001_a", events: events)

      assert [digest, replication] = Enum.take(actions, -2)

      assert digest["action"] == "#{@premis}.messageDigestCalculation"
      assert digest["softwareAgent"] == %{"name" => "Meadow", "version" => "1.2.3"}

      assert digest["parameters"][@premis]["fixity"] ==
               %{"messageDigestAlgorithm" => "SHA-256", "messageDigest" => "abc"}

      assert replication["action"] == "#{@premis}.replication"
      assert replication["description"] == "Copied to preservation storage"
    end

    test "gives a file with no events a bare created action" do
      {:ok, provenance} = Provenance.parse(~s({"files": [{"accessionNumber": "abc"}]}))

      assert Provenance.manifest(provenance, "abc") ==
               {:ok,
                %{
                  digital_source_type:
                    "http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture",
                  actions: [
                    %{
                      "action" => "c2pa.created",
                      "digitalSourceType" =>
                        "http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture"
                    }
                  ]
                }}
    end

    test "tolerates a file whose parts aren't what they should be" do
      {:ok, provenance} =
        Provenance.parse(
          Jason.encode!(%{
            files: [%{accessionNumber: "abc", imageQualityRunIds: "gt"}, "not a file"],
            events: [
              "not an event",
              %{eventType: "capture", linkingObjects: [%{objectId: "abc", role: "outcome"}]},
              %{linkingObjects: "abc", linkingAgents: [%{agentId: "missing"}]}
            ],
            agents: %{},
            imageQuality: [nil],
            work: %{rights: "all of them"},
            c2pa: %{digitalSourceType: nil}
          })
        )

      assert {:ok, %{actions: [%{"action" => "c2pa.created"}]}} =
               Provenance.manifest(provenance, "abc")
    end
  end

  defp meadow,
    do: %{
      "name" => "Meadow",
      "type" => "software",
      "role" => "executing program",
      "version" => "1.2.3"
    }
end
