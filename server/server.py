from fastapi import FastAPI, Request
import uvicorn

app = FastAPI()

@app.post("/analyze")
async def analyze(req: Request):
    data = await req.json()
    logs = data.get("logs", [])

    distances, obstacles, circuits = [], 0, 0
    for l in logs:
        t = l.get("text", "")
        if l.get("type") == "obstacle":
            obstacles += 1
        if l.get("type") == "circuit":
            circuits += 1
        if t.startswith("Distance"):
            try:
                d = int(t.split()[1])
                if d < 900:
                    distances.append(d)
            except (ValueError, IndexError):
                pass

    lines = [f"Mode : {data.get('mode')}",
             f"Circuits comptés : {data.get('circuits_count')}",
             f"Obstacles détectés : {obstacles}",
             f"Mesures analysées : {len(logs)}"]
    if distances:
        lines.append(f"Distance moyenne : {sum(distances)//len(distances)} cm "
                     f"(min {min(distances)} cm)")
    if obstacles > 3:
        lines.append("Conseil : beaucoup d'obstacles, vérifie le parcours.")
    return {"analysis": "\n".join(lines)}

if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=8000)
