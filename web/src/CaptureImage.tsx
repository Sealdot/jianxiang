import { useState } from "react";
import { ArrowUpRight } from "lucide-react";
import { fileURL, previewURL } from "./data";

export function CaptureImage({ digest, name, primary = false }: { digest: string; name: string; primary?: boolean }) {
  const [expanded, setExpanded] = useState(false);
  return (
    <div className={primary ? "capture-image capture-image-primary" : "capture-image"}>
      <div className="capture-image-row">
        <img className="capture-image-thumb" src={previewURL(digest)} alt={primary ? "Original image preview" : ""} />
        <div>
          <p className="capture-image-name">{name}</p>
          <div className="capture-image-links">
            <button type="button" className="text-button" aria-expanded={expanded}
              onClick={() => setExpanded(!expanded)}>
              {expanded ? "Hide preview" : "Show preview"}
            </button>
            <a href={fileURL(digest)} target="_blank" rel="noreferrer">
              View original <ArrowUpRight size={14} aria-hidden="true" />
            </a>
          </div>
        </div>
      </div>
      {expanded && <img className="capture-image-large" src={previewURL(digest)} alt={name} />}
    </div>
  );
}
